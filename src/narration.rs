//! Record Voice: tune a microphone, then record narration to WAV for video editing.
use super::*;
use layout::{green, LINE, MUTED, RED, tr};
pub use quant::narration_core::Settings;
use quant::narration_core::{Chain, FRAME, MEASURE_SECS, RATE, Wav, db, tune};
use std::{collections::VecDeque, thread};

#[derive(Default)]
struct State {
    settings: Settings,
    peak: f32,
    clipped: Option<Instant>,
    writer: Option<Wav>,
    samples: u64,
    measure: Option<(Vec<f32>, f32)>,
    saved: Option<std::io::Result<PathBuf>>,
    error: String,
}
struct Worker {
    alive: Arc<AtomicBool>,
    state: Arc<Mutex<State>>,
    thread: Option<thread::JoinHandle<()>>,
}
impl Drop for Worker {
    fn drop(&mut self) {
        self.alive.store(false, SeqCst);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
        if let Some(w) = self.state.lock().unwrap().writer.take() {
            let _ = w.finish();
        }
    }
}
fn run(mic: &str, hwnd: isize, alive: &AtomicBool, state: &Mutex<State>) -> Result<()> {
    let mut chain = Chain::new();
    let mut mono = Vec::with_capacity(FRAME * 4);
    sound::microphone(mic, alive, |samples: &mut VecDeque<f32>| {
        // Windows draws no frame for a window in the tray, so the page cannot
        // close the microphone itself. A running recording goes on.
        if hwnd != 0 && unsafe { IsWindowVisible(hwnd as _) } == 0 && state.lock().unwrap().writer.is_none() {
            alive.store(false, SeqCst);
            return;
        }
        while samples.len() >= 2 {
            let (l, r) = (samples.pop_front().unwrap(), samples.pop_front().unwrap());
            mono.push((l + r) * 0.5);
        }
        while mono.len() >= FRAME {
            let mut frame = [0.; FRAME];
            frame.copy_from_slice(&mono[..FRAME]);
            mono.drain(..FRAME);
            let mut s = state.lock().unwrap();
            let raw = chain.process(&s.settings, &mut frame);
            let peak = frame.iter().fold(0f32, |m, x| m.max(x.abs()));
            s.peak = s.peak.max(peak);
            if peak > 0.89 {
                s.clipped = Some(Instant::now());
            }
            if let Some((blocks, top)) = &mut s.measure {
                let rms = (raw.iter().map(|x| x * x).sum::<f32>() / FRAME as f32).sqrt();
                blocks.push(rms);
                *top = raw.iter().fold(*top, |m, x| m.max(x.abs()));
            }
            if let Some(w) = &mut s.writer {
                if let Err(e) = w.write(&frame) {
                    s.error = e.to_string();
                    if let Some(w) = s.writer.take() {
                        s.saved = Some(w.finish());
                    }
                } else {
                    s.samples += FRAME as u64;
                }
            }
        }
    })
    .map_err(|e| e.to_string())
}

#[derive(Default)]
pub struct Panel {
    devices: Option<mpsc::Receiver<Vec<(String, String, bool)>>>,
    inputs: Vec<(String, String)>,
    worker: Option<Worker>,
    /// When to open a lost microphone again.
    retry: Option<Instant>,
    measuring: Option<Instant>,
    shown: bool,
    level: f32,
    message: String,
    last: Option<PathBuf>,
}
impl Panel {
    pub fn recording(&self) -> bool {
        self.worker
            .as_ref()
            .is_some_and(|w| w.state.lock().unwrap().writer.is_some())
    }
    pub fn stop(&mut self) {
        self.worker = None;
        self.measuring = None;
    }
    /// Keeps the microphone open only while the page is visible or recording.
    pub fn idle(&mut self) {
        if !std::mem::take(&mut self.shown) && !self.recording() {
            self.stop();
        }
    }
    /// Saves the take and lets go of a microphone that has closed, for example
    /// an unplugged one. The page opens it again once it is back.
    fn collect(&mut self) {
        if !self.worker.as_ref().is_some_and(|w| w.thread.as_ref().is_none_or(|t| t.is_finished())) {
            return;
        }
        if let Some(w) = self.worker.take() {
            let mut s = w.state.lock().unwrap();
            if !s.error.is_empty() {
                self.message = std::mem::take(&mut s.error);
                self.retry = Some(Instant::now() + Duration::from_secs(2));
            }
            match s.writer.take().map(Wav::finish).or(s.saved.take()) {
                Some(Ok(path)) => self.last = Some(path),
                Some(Err(e)) => self.message = e.to_string(),
                None => {}
            }
        }
        self.measuring = None;
    }
    fn start(&mut self, settings: &Settings, hwnd: isize) {
        let alive = Arc::new(AtomicBool::new(true));
        let state = Arc::new(Mutex::new(State {
            settings: settings.clone(),
            ..Default::default()
        }));
        let (a, s, mic) = (alive.clone(), state.clone(), settings.mic.clone());
        let thread = thread::spawn(move || {
            if let Err(e) = run(&mic, hwnd, &a, &s) {
                s.lock().unwrap().error = e;
            }
        });
        self.worker = Some(Worker {
            alive,
            state,
            thread: Some(thread),
        });
    }
    pub fn ui(&mut self, ui: &mut Ui, en: bool, settings: &mut Settings, folder: &Path, hwnd: isize) {
        let real = hwnd != 0;
        let t = |cs, eng| tr(en, cs, eng);
        self.shown = true;
        let width = ui.available_width();
        if self.devices.is_none() && real {
            let (tx, rx) = mpsc::channel();
            let ctx = ui.ctx().clone();
            self.devices = Some(rx);
            thread::spawn(move || {
                let _ = tx.send(sound::devices());
                ctx.request_repaint();
            });
        }
        if let Some(rx) = &self.devices
            && let Ok(list) = rx.try_recv()
        {
            self.inputs = list.into_iter().filter(|d| d.2).map(|d| (d.0, d.1)).collect();
            if !self.inputs.iter().any(|(id, _)| id == &settings.mic) {
                settings.mic = self.inputs.first().map(|d| d.0.clone()).unwrap_or_default();
            }
        }
        if real && self.inputs.is_empty() {
            ui.colored_label(MUTED, t("Mikrofon nenalezen", "No microphone detected"));
        }
        let r = ui.allocate_space(vec2(width, 32.)).1;
        let before = settings.mic.clone();
        controls::combo(ui, r.with_max_x(r.right() - 84.), "narration-mic", "", &mut settings.mic, &self.inputs);
        if controls::choice(ui, r.with_min_x(r.right() - 78.), t("Obnovit", "Refresh"), false).clicked() {
            self.devices = None;
        }
        self.collect();
        let recording = self.recording();
        if settings.mic != before && !recording {
            self.stop();
            self.retry = None;
        }
        if self.worker.is_none() && real && !settings.mic.is_empty() {
            if self.retry.is_none_or(|at| Instant::now() >= at) {
                self.start(settings, hwnd);
            }
            ui.ctx().request_repaint_after(Duration::from_millis(500));
        }
        // Read the live state once per frame.
        let mut done = None;
        let mut elapsed = 0.;
        let mut clipped = false;
        if let Some(w) = &self.worker {
            let mut s = w.state.lock().unwrap();
            s.settings.clone_from(settings);
            let peak = std::mem::take(&mut s.peak);
            self.level = if peak > self.level { peak } else { self.level * 0.9 + peak * 0.1 };
            clipped = s.clipped.is_some_and(|c| c.elapsed() < Duration::from_secs(2));
            elapsed = s.samples as f32 / RATE as f32;
            if let Some(saved) = s.saved.take() {
                match saved {
                    Ok(path) => self.last = Some(path),
                    Err(e) => self.message = e.to_string(),
                }
            }
            if !s.error.is_empty() {
                self.message = std::mem::take(&mut s.error);
            }
            if self.measuring.is_some_and(|m| m.elapsed().as_secs_f32() >= MEASURE_SECS) {
                done = s.measure.take();
            }
            ui.ctx().request_repaint_after(Duration::from_millis(33));
        }
        if let Some((blocks, peak)) = done {
            self.measuring = None;
            self.message = match tune(blocks, peak) {
                Some((gain, denoise, voice, noise)) => {
                    settings.gain = gain;
                    settings.denoise |= denoise;
                    settings.low_cut = true;
                    settings.leveler = true;
                    let quiet = if gain >= 30. {
                        t(" Mikrofon je velmi tichý, zvyš ho v nástroji Mikrofon.", " The microphone is very quiet. Raise it in the Microphone tool.")
                    } else {
                        ""
                    };
                    if en {
                        format!("Voice {voice:.0} dB, noise {noise:.0} dB. Gain set to {gain:+.1} dB.{quiet}")
                    } else {
                        format!("Hlas {voice:.0} dB, šum {noise:.0} dB. Zesílení {gain:+.1} dB.{quiet}")
                    }
                }
                None => t("Hlas nebyl slyšet. Mluv normálně blíž k mikrofonu a zkus to znovu.", "No clear voice detected. Speak normally closer to the microphone and try again.").into(),
            };
        }
        meter(ui, self.level, clipped, en);
        controls::decimal(ui, t("Zesílení (dB)", "Gain (dB)"), &mut settings.gain, -20., 30., 0.5, 1);
        ui.horizontal_wrapped(|ui| {
            controls::checkbox(ui, &mut settings.denoise, t("Potlačit šum", "Noise removal"));
            controls::checkbox(ui, &mut settings.low_cut, t("Odstranit hučení", "Low cut"));
            controls::checkbox(ui, &mut settings.leveler, t("Vyrovnat hlasitost", "Leveler"));
        });
        let half = (width - 6.) / 2.;
        let r = ui.allocate_space(vec2(width, 34.)).1;
        let tune_rect = r.with_max_x(r.left() + half);
        if let Some(m) = self.measuring {
            let left = (MEASURE_SECS - m.elapsed().as_secs_f32()).ceil().max(1.);
            controls::choice(ui, tune_rect, &format!("{} · {left:.0} s", t("Mluv normálně", "Speak normally")), true);
        } else if ui
            .add_enabled_ui(self.worker.is_some() && !recording, |ui| {
                controls::choice(ui, tune_rect, t("Doladit automaticky", "Auto-tune"), false)
            })
            .inner
            .clicked()
            && let Some(w) = &self.worker
        {
            w.state.lock().unwrap().measure = Some((Vec::new(), 0.));
            self.measuring = Some(Instant::now());
            self.message.clear();
        }
        let rec_rect = r.with_min_x(r.right() - half);
        let label = if recording {
            format!("{} · {}", t("Zastavit", "Stop"), overlay::elapsed(elapsed as u64))
        } else {
            t("Nahrát", "Record").to_owned()
        };
        if ui
            .add_enabled_ui(self.worker.is_some() && self.measuring.is_none(), |ui| {
                controls::button(ui, rec_rect, &label, true, true)
            })
            .inner
            .clicked()
            && let Some(w) = &self.worker
        {
            let mut s = w.state.lock().unwrap();
            if let Some(wav) = s.writer.take() {
                s.saved = Some(wav.finish());
            } else {
                let name = format!("QUANT Voice {}.wav", chrono::Local::now().format("%Y-%m-%d %H-%M-%S"));
                let folder = folder.join("Voice");
                match fs::create_dir_all(&folder).and_then(|_| Wav::create(folder.join(name))) {
                    Ok(wav) => {
                        s.writer = Some(wav);
                        s.samples = 0;
                        self.message.clear();
                    }
                    Err(e) => self.message = e.to_string(),
                }
            }
        }
        if !self.message.is_empty() {
            ui.colored_label(if self.message.contains("dB") || self.message.contains("koš") || self.message.contains("Recycle") { green() } else { RED }, &self.message);
        }
        if let Some(path) = self.last.clone() {
            ui.horizontal_wrapped(|ui| {
                ui.colored_label(MUTED, path.file_name().unwrap_or_default().to_string_lossy());
                if ui.button(t("Přehrát", "Play")).clicked() {
                    let _ = system::explore(&path, false);
                }
                if ui.button(t("Ve složce", "Show in folder")).clicked() {
                    let _ = system::explore(&path, true);
                }
                // Goes to the Recycle Bin, so a wrong click can be undone there.
                if ui
                    .button(RichText::new(t("Smazat", "Delete")).color(RED))
                    .on_hover_text(t("Přesune záznam do koše.", "Moves the take to the Recycle Bin."))
                    .clicked()
                {
                    match system::trash(&path) {
                        Ok(()) => {
                            self.last = None;
                            self.message = t("Záznam je v koši.", "The take is in the Recycle Bin.").into();
                        }
                        Err(e) => self.message = e,
                    }
                }
            });
        }
        controls::hint(
            ui,
            t(
                "Mluv normálně. Ukazatel má končit v zelené zóně, červená znamená přebuzení. WAV 48 kHz vlož rovnou do střihu.",
                "Speak normally. The meter should end in the green zone, red means clipping. Drop the 48 kHz WAV straight into your editor.",
            ),
        );
    }
}
fn meter(ui: &mut Ui, level: f32, clipped: bool, en: bool) {
    let r = ui.allocate_space(vec2(ui.available_width(), 18.)).1;
    let p = ui.painter();
    let x = |d: f32| r.left() + r.width() * ((d + 60.) / 60.).clamp(0., 1.);
    p.rect_filled(r, 5, Color32::from_gray(28));
    p.rect_filled(
        Rect::from_x_y_ranges(x(-18.)..=x(-6.), r.y_range()),
        0,
        Color32::from_rgb(28, 58, 38),
    );
    let d = db(level);
    let color = if clipped || d > -1. {
        RED
    } else if d > -6. {
        Color32::from_rgb(230, 190, 70)
    } else {
        green()
    };
    p.rect_filled(Rect::from_x_y_ranges(r.left()..=x(d), r.y_range()), 5, color);
    p.rect_stroke(r, 5, Stroke::new(1_f32, LINE), StrokeKind::Inside);
    let text = if clipped {
        tr(en, "Přebuzeno", "Clipping").to_owned()
    } else {
        format!("{:.0} dB", d.max(-60.))
    };
    p.text(r.right_center() - vec2(6., 0.), Align2::RIGHT_CENTER, text, controls::font(11., true), Color32::WHITE);
}

#[test]
fn an_unplugged_microphone_saves_the_take() {
    let dir = tempfile::tempdir().unwrap();
    let state = State { writer: Some(Wav::create(dir.path().join("a.wav")).unwrap()), error: "gone".into(), ..Default::default() };
    let thread = thread::spawn(|| {});
    while !thread.is_finished() {
        thread::yield_now();
    }
    let worker = Worker { alive: Default::default(), state: Arc::new(Mutex::new(state)), thread: Some(thread) };
    let mut p = Panel { worker: Some(worker), ..Default::default() };
    p.collect();
    assert!(p.worker.is_none() && !p.recording() && p.retry.is_some());
    assert_eq!((p.message.as_str(), p.last), ("gone", Some(dir.path().join("a.wav"))));
}
#[test]
#[ignore = "Opens the default microphone for one second"]
fn records_default_microphone() {
    let dir = tempfile::tempdir().unwrap();
    let state = Arc::new(Mutex::new(State::default()));
    state.lock().unwrap().writer = Some(Wav::create(dir.path().join("mic.wav")).unwrap());
    let alive = Arc::new(AtomicBool::new(true));
    let (a, s) = (alive.clone(), state.clone());
    let t = thread::spawn(move || run("", 0, &a, &s));
    thread::sleep(Duration::from_millis(1200));
    alive.store(false, SeqCst);
    t.join().unwrap().unwrap();
    let path = state.lock().unwrap().writer.take().unwrap().finish().unwrap();
    let len = fs::metadata(path).unwrap().len();
    assert!(len > 44 + RATE as u64, "{len}");
}
