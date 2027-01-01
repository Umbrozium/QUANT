//! Speech to text for the assistant. The text appears while the user talks: one
//! FFmpeg with the Whisper filter stays open and writes the recording so far down
//! again and again. The sound stays in memory and never leaves this PC.
use super::*;
use quant::narration_core::RATE;
use sha2::{Digest, Sha256};
use std::{
    collections::VecDeque,
    io::{BufRead, BufReader, Read, Write},
    process::{Child, Command, Stdio},
};

/// Whisper "small" knows about 100 languages and is quick enough without a
/// graphics card. MIT license: https://huggingface.co/ggerganov/whisper.cpp
const MODEL: &str = "ggml-small-q5_1.bin";
const ADDRESS: &str = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-small-q5_1.bin";
const SIZE: u64 = 190_085_487;
const DIGEST: &str = "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb";
/// Longest dictation, and how long to wait for the first word.
const LONGEST: f32 = 120.;
const PATIENCE: f32 = 8.;
/// This much silence ends the dictation. The text is already there by then.
const PAUSE: f32 = 2.5;
/// In a loud room there is no silence. Then the same text for this long ends it.
const SETTLED: Duration = Duration::from_secs(5);
/// Samples in 50 ms, the step of the loudness.
const PIECE: usize = RATE as usize / 20;
/// Whisper gets windows of this many seconds: the speech and silence after it.
const WINDOW: usize = 30;
/// Longest speech in one window.
const FULL: usize = (WINDOW - 1) * RATE as usize;
/// After this much speech a short pause closes the window. Its text stays as it is.
const ENOUGH: usize = 8 * RATE as usize;
const BREATH: f32 = 0.5;
/// New speech that is worth another look. More looks only cost graphics power.
const STEP: usize = RATE as usize * 3 / 10;
/// FFmpeg passes the sound on in frames of 100 ms.
const FRAME: usize = RATE as usize / 10;
/// Loudness values that the page shows.
const LEVELS: usize = 40;

#[derive(Clone, PartialEq, Debug)]
pub enum Phase {
    /// Loaded percent of the model.
    Download(u64),
    Listen,
    /// The microphone is closed and the last words are on their way.
    Write,
    /// Whether it worked. The words are in `text`.
    Done(Result<()>),
}
/// What the page shows of a running job.
#[derive(Default)]
struct Live {
    text: String,
    /// The last loudness values from 0 to 1.
    levels: VecDeque<f32>,
}
pub struct Job {
    phase: Arc<Mutex<Phase>>,
    live: Arc<Mutex<Live>>,
    alive: Arc<AtomicBool>,
    /// The user has finished before the pause.
    enough: Arc<AtomicBool>,
}
impl Drop for Job {
    fn drop(&mut self) {
        self.alive.store(false, SeqCst);
    }
}
impl Job {
    fn start(first: Phase, ctx: &Context, live: Arc<Mutex<Live>>, enough: Arc<AtomicBool>, work: impl FnOnce(&dyn Fn(Phase), &AtomicBool) -> Result<()> + Send + 'static) -> Self {
        let job = Self {
            phase: Arc::new(Mutex::new(first)),
            live,
            alive: Arc::new(AtomicBool::new(true)),
            enough,
        };
        let (phase, alive, ctx) = (job.phase.clone(), job.alive.clone(), ctx.clone());
        std::thread::spawn(move || {
            let show = |p| {
                *phase.lock().unwrap() = p;
                ctx.request_repaint();
            };
            show(Phase::Done(work(&show, &alive)));
        });
        job
    }
    /// The question must not start on its own later, when the user opens the
    /// hidden window again.
    pub fn download(ctx: &Context, hwnd: isize) -> Self {
        Self::start(Phase::Download(0), ctx, Default::default(), Default::default(), move |show, alive| {
            download(&folder(), show, alive)?;
            if visible(hwnd) { Ok(()) } else { Err("cancelled".into()) }
        })
    }
    pub fn listen(ctx: &Context, hwnd: isize) -> Self {
        let live = Arc::new(Mutex::new(Live::default()));
        let enough = Arc::new(AtomicBool::new(false));
        let (l, e, c) = (live.clone(), enough.clone(), ctx.clone());
        Self::start(Phase::Listen, ctx, live, enough, move |show, alive| {
            tidy(&folder());
            let speech = Mutex::new(Speech::default());
            let wanted = || alive.load(SeqCst) && visible(hwnd);
            let mut whisper = Whisper::start(&folder())?;
            let (input, lines) = whisper.ends()?;
            std::thread::scope(|scope| {
                let writer = scope.spawn(|| {
                    write_down(input, lines, &speech, &|text| {
                        l.lock().unwrap().text = text;
                        c.request_repaint();
                    })
                });
                let heard = record(&speech, &wanted, &e, &|level| {
                    let levels = &mut l.lock().unwrap().levels;
                    if levels.len() == LEVELS {
                        levels.pop_front();
                    }
                    levels.push_back(level);
                    c.request_repaint();
                });
                speech.lock().unwrap().over = true;
                if heard == Ok(true) {
                    show(Phase::Write);
                    while !writer.is_finished() && wanted() {
                        std::thread::sleep(Duration::from_millis(10));
                    }
                }
                // This also ends a pass that nobody needs any more.
                whisper.stop();
                let written = writer.join().map_err(|_| "whisper")?;
                if !wanted() {
                    return Err("cancelled".into());
                }
                if !heard? {
                    return Err("silence".into());
                }
                written?;
                if l.lock().unwrap().text.is_empty() { Err("silence".into()) } else { Ok(()) }
            })
        })
    }
    pub fn phase(&self) -> Phase {
        self.phase.lock().unwrap().clone()
    }
    /// The words so far.
    pub fn text(&self) -> String {
        self.live.lock().unwrap().text.clone()
    }
    pub fn levels(&self) -> Vec<f32> {
        self.live.lock().unwrap().levels.iter().copied().collect()
    }
    /// A job that seems to listen, for the preview pictures.
    #[cfg(test)]
    pub fn demo(text: &str) -> Self {
        let levels = (0..LEVELS).map(|i| ((i as f32 * 0.7).sin() * (i as f32 * 0.19).cos()).abs()).collect();
        let live = Live { text: text.into(), levels };
        Self { phase: Arc::new(Mutex::new(Phase::Listen)), live: Arc::new(Mutex::new(live)), alive: Default::default(), enough: Default::default() }
    }
    pub fn finish(&self) {
        self.enough.store(true, SeqCst);
    }
}
/// Windows does not redraw a hidden window, so the page cannot notice it itself.
fn visible(hwnd: isize) -> bool {
    hwnd == 0 || unsafe { IsWindowVisible(hwnd as _) != 0 && IsIconic(hwnd as _) == 0 }
}
/// Removes recordings and partial downloads that a closed QUANT left behind.
fn tidy(folder: &Path) {
    for entry in fs::read_dir(folder).into_iter().flatten().flatten() {
        let old = || entry.metadata().and_then(|m| m.modified()).ok()?.elapsed().ok();
        if entry.file_name().to_string_lossy().starts_with(".tmp") && old().is_some_and(|age| age > Duration::from_secs(3600)) {
            let _ = fs::remove_dir_all(entry.path());
        }
    }
}
fn folder() -> PathBuf {
    dir().join("speech")
}
pub fn ready() -> bool {
    fs::metadata(folder().join(MODEL)).is_ok_and(|m| m.len() == SIZE)
}
fn download(folder: &Path, show: &dyn Fn(Phase), alive: &AtomicBool) -> Result<()> {
    fs::create_dir_all(folder).map_err(err)?;
    tidy(folder);
    let work = tempfile::tempdir_in(folder).map_err(err)?;
    let part = work.path().join(MODEL);
    let curl = PathBuf::from(std::env::var_os("SystemRoot").ok_or("Windows")?).join(r"System32\curl.exe");
    let mut child = engine::hidden(Command::new(curl))
        .args(["-q", "--fail", "--silent", "--location", "--proto", "=https", "--max-time", "1800", "--speed-limit", "1", "--speed-time", "20"])
        .arg(ADDRESS)
        // The data goes through QUANT, so curl ends together with it.
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(err)?;
    let saved = save(child.stdout.take().unwrap(), &part, show, alive);
    if saved.is_err() {
        let _ = child.kill();
    }
    let done = child.wait().map_err(err)?.success();
    let digest = saved?;
    if !done {
        return Err("network".into());
    }
    if digest != DIGEST {
        return Err("damaged".into());
    }
    fs::rename(part, folder.join(MODEL)).map_err(err)
}
/// Writes the incoming model to a file and returns its SHA-256.
fn save(mut data: impl Read, file: &Path, show: &dyn Fn(Phase), alive: &AtomicBool) -> Result<String> {
    let mut out = fs::File::create(file).map_err(err)?;
    let mut hash = Sha256::new();
    let (mut size, mut percent) = (0, 0);
    let mut buffer = vec![0; 1 << 16];
    loop {
        let n = data.read(&mut buffer).map_err(err)?;
        if !alive.load(SeqCst) {
            return Err("cancelled".into());
        }
        if n == 0 {
            return Ok(format!("{:x}", hash.finalize()));
        }
        size += n as u64;
        if size > SIZE {
            return Err("damaged".into());
        }
        hash.update(&buffer[..n]);
        out.write_all(&buffer[..n]).map_err(err)?;
        if size * 100 / SIZE != percent {
            percent = size * 100 / SIZE;
            show(Phase::Download(percent));
        }
    }
}

/// Notices when somebody starts and stops talking.
struct Ear {
    /// Loudness of the quiet room.
    floor: f32,
    /// The quietest piece of the first moment.
    first: f32,
    seconds: f32,
    quiet: f32,
    spoken: f32,
}
impl Default for Ear {
    fn default() -> Self {
        Self { floor: 0.004, first: 1., seconds: 0., quiet: 0., spoken: 0. }
    }
}
impl Ear {
    /// Takes the loudness of the next piece. Returns true when the question is over.
    fn hear(&mut self, level: f32, seconds: f32) -> bool {
        self.seconds += seconds;
        // A fan or a street is there before the first word. The limit keeps
        // somebody audible who talks at once. Many devices start with zeros.
        if self.seconds < 0.4 && level > 0.0005 {
            self.first = self.first.min(level);
            self.floor = self.first.clamp(0.004, 0.012);
        }
        if level > (self.floor * 3.).max(0.008) {
            self.spoken += seconds;
            self.quiet = 0.;
            // Steady noise such as a fan slowly becomes the new floor.
            self.floor = (self.floor * (1. + 0.3 * seconds)).min(0.05);
        } else {
            self.quiet += seconds;
            self.floor += (level - self.floor) * (seconds * 2.).min(1.);
        }
        self.seconds > LONGEST || if self.heard() { self.quiet > PAUSE } else { self.seconds > PATIENCE }
    }
    /// A click of the mouse is shorter than any word.
    fn heard(&self) -> bool {
        self.spoken > 0.2
    }
}
/// The recording that the microphone fills and Whisper reads.
#[derive(Default)]
struct Speech {
    samples: Vec<i16>,
    /// End of the last loud piece. There are no words after it.
    voiced: usize,
    /// Everything before this sample gets its final text now.
    cut: Option<usize>,
    /// The microphone is closed.
    over: bool,
    /// The text no longer changes although it is loud.
    settled: bool,
}
impl Speech {
    fn add(&mut self, piece: &[f32], loud: bool, quiet: f32) {
        self.samples.extend(piece.iter().map(|x| (x.clamp(-1., 1.) * 32767.) as i16));
        let len = self.samples.len();
        if loud {
            // The end of a word is quieter than the word.
            self.voiced = len;
        }
        if self.cut.is_none() && (self.voiced > ENOUGH && quiet >= BREATH || len >= FULL) {
            self.cut = Some(len);
        }
    }
}
/// Records the default microphone. Returns false if nobody spoke.
fn record(speech: &Mutex<Speech>, wanted: &dyn Fn() -> bool, enough: &AtomicBool, level: &dyn Fn(f32)) -> Result<bool> {
    let mut ear = Ear::default();
    let start = Instant::now();
    let open = AtomicBool::new(true);
    let mut mono = Vec::with_capacity(PIECE);
    sound::microphone("", &open, |samples| {
        while samples.len() >= 2 {
            let (l, r) = (samples.pop_front().unwrap(), samples.pop_front().unwrap());
            mono.push((l + r) * 0.5);
            if mono.len() < PIECE {
                continue;
            }
            let loudness = (mono.iter().map(|x| x * x).sum::<f32>() / PIECE as f32).sqrt();
            let over = ear.hear(loudness, PIECE as f32 / RATE as f32);
            // Before the first real word there is nothing to write down.
            let loud = ear.heard() && ear.quiet < 0.3;
            speech.lock().unwrap().add(&mono, loud, ear.quiet);
            mono.clear();
            level((loudness * 8.).min(1.));
            if over {
                open.store(false, SeqCst);
                return;
            }
        }
        // Some virtual microphones open but never send a sound.
        let stuck = start.elapsed().as_secs_f32() > LONGEST + 5.;
        if enough.load(SeqCst) || !wanted() || stuck || speech.lock().unwrap().settled {
            open.store(false, SeqCst);
        }
    })
    .map_err(|_| "microphone")?;
    let asked = enough.load(SeqCst);
    if asked && !ear.heard() {
        // A very quiet voice. The user knows better.
        let mut speech = speech.lock().unwrap();
        speech.voiced = speech.samples.len();
    }
    Ok(ear.heard() || asked)
}
/// An FFmpeg that keeps the Whisper model loaded. It ends together with this value.
struct Whisper(Child);
impl Whisper {
    /// The name of the model is relative, as drive letters and spaces would need
    /// quotes in the filter options.
    fn start(folder: &Path) -> Result<Self> {
        // Each frame gets a mark, so a window without words has an end as well.
        let filter = format!(
            "aresample=16000,asetnsamples=1600,ametadata=add:key=n:value=1,whisper=model={MODEL}:language=auto:queue={WINDOW},ametadata=print:file=-:direct=1"
        );
        let rate = RATE.to_string();
        engine::hidden(Command::new(engine::tools().join("ffmpeg.exe")))
            .current_dir(folder)
            .args(["-v", "quiet", "-probesize", "32", "-analyzeduration", "0", "-f", "s16le", "-ar", &rate, "-ac", "1"])
            .args(["-i", "pipe:0", "-af", &filter, "-f", "null", "NUL"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map(Self)
            .map_err(err)
    }
    fn ends(&mut self) -> Result<(impl Write + use<>, impl BufRead + use<>)> {
        let (input, output) = (self.0.stdin.take(), self.0.stdout.take());
        Ok((input.ok_or("whisper")?, BufReader::new(output.ok_or("whisper")?)))
    }
    fn stop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
impl Drop for Whisper {
    fn drop(&mut self) {
        self.stop();
    }
}
/// Sends windows of speech to FFmpeg and reads their text.
struct Writer<W, R> {
    input: W,
    lines: R,
    /// Frames that FFmpeg must have passed on when the current window is done.
    frames: usize,
}
impl<W: Write, R: BufRead> Writer<W, R> {
    fn new(mut input: W, lines: R) -> Result<Self> {
        // The filter starts when one more frame arrives than fits. These two frames
        // of silence always wait in front, so no window waits for the next one.
        input.write_all(&[0; FRAME * 2 * 2]).map_err(|_| "whisper")?;
        Ok(Self { input, lines, frames: 0 })
    }
    fn window(&mut self, speech: &[i16]) -> Result<String> {
        let mut bytes: Vec<u8> = speech.iter().flat_map(|s| s.to_le_bytes()).collect();
        bytes.resize(WINDOW * RATE as usize * 2, 0);
        self.input.write_all(&bytes).and_then(|()| self.input.flush()).map_err(|_| "whisper")?;
        self.frames += WINDOW * RATE as usize / FRAME;
        let (mut text, mut line) = (String::new(), Vec::new());
        loop {
            line.clear();
            if self.lines.read_until(b'\n', &mut line).map_err(|_| "whisper")? == 0 {
                return Err("whisper".into());
            }
            let line = String::from_utf8_lossy(&line);
            if let Some(words) = line.strip_prefix("lavfi.whisper.text=") {
                text = clean(words);
            } else if let Some(frame) = line.strip_prefix("frame:")
                && frame.split_whitespace().next().and_then(|n| n.parse().ok()).is_some_and(|n: usize| n >= self.frames)
            {
                return Ok(text);
            }
        }
    }
}
/// Keeps the text up to date until the recording is over.
fn write_down(input: impl Write, lines: impl BufRead, speech: &Mutex<Speech>, show: &dyn Fn(String)) -> Result<()> {
    let mut writer = Writer::new(input, lines)?;
    // Text of the closed windows, the last two answers for the open one, and the
    // end of the speech that has an answer already.
    let (mut kept, mut live, mut shown, mut done) = (String::new(), String::new(), String::new(), 0);
    let mut changed = Instant::now();
    loop {
        let (part, whole, cut, over) = {
            let speech = speech.lock().unwrap();
            // A little silence after the last word helps Whisper to finish it.
            let last = speech.voiced + RATE as usize / 4;
            let end = speech.cut.unwrap_or(speech.samples.len()).min(last).min(FULL);
            let whole = end == last || speech.cut.is_some() || speech.over;
            let new = speech.voiced > 0 && end > done && (whole || end >= done + STEP);
            (new.then(|| speech.samples[..end].to_vec()), whole, speech.cut, speech.over)
        };
        if let Some(part) = part {
            done = part.len();
            let start = Instant::now();
            let text = writer.window(&part)?;
            // Whisper guesses how an open sentence goes on. Words count once two answers
            // agree, or at once if the speaker pauses or the PC is slow.
            let sure = if whole || start.elapsed() > Duration::from_secs(1) { text.clone() } else { agreed(&live, &text) };
            live = text;
            if sure != shown && (whole || sure.len() >= shown.len()) {
                shown = sure;
                changed = Instant::now();
                show(join(&kept, &shown));
            } else if !shown.is_empty() && changed.elapsed() > SETTLED {
                speech.lock().unwrap().settled = true;
            }
        } else if let Some(cut) = cut {
            let mut speech = speech.lock().unwrap();
            speech.samples.drain(..cut);
            speech.voiced = speech.voiced.saturating_sub(cut);
            speech.cut = None;
            kept = join(&kept, &live);
            (live, shown, done) = (String::new(), String::new(), 0);
        } else if over {
            return Ok(());
        } else {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}
/// The first words of the new answer that the one before had as well.
fn agreed(before: &str, now: &str) -> String {
    let plain = |word: &str| word.trim_matches(|c: char| !c.is_alphanumeric()).to_lowercase();
    let same = before.split(' ').zip(now.split(' ')).take_while(|(a, b)| plain(a) == plain(b));
    same.map(|(_, word)| word).collect::<Vec<_>>().join(" ")
}
/// Puts new words after the ones that are already there.
pub fn join(before: &str, words: &str) -> String {
    let gap = if before.is_empty() || words.is_empty() || before.ends_with(char::is_whitespace) { "" } else { " " };
    format!("{before}{gap}{words}")
}
/// Leaves out notes such as "[Music]" and text without any word. FFmpeg joins
/// sentences without a space, so that is added.
fn clean(text: &str) -> String {
    let mut out = String::new();
    let mut end = None;
    for c in text.chars() {
        match (end, c) {
            (Some(e), _) if c == e => end = None,
            (Some(_), _) => {}
            (None, '[') => end = Some(']'),
            (None, '(') => end = Some(')'),
            (None, '*' | '♪') => {}
            (None, _) if c.is_uppercase() && ends_sentence(&out) => out.extend([' ', c]),
            _ => out.push(c),
        }
    }
    let words = out.split_whitespace().collect::<Vec<_>>().join(" ");
    if words.chars().any(|c| c.is_alphanumeric() && !('\u{250}'..='\u{2af}').contains(&c)) { words } else { String::new() }
}
/// Whether the text ends with a sentence and not with an abbreviation such as "U.".
fn ends_sentence(text: &str) -> bool {
    let word = text.trim_end_matches(['.', '!', '?', '…']);
    word.len() < text.len() && word.chars().rev().take_while(|c| !c.is_whitespace() && *c != '.').count() > 1
}
pub fn reason(error: &str, en: bool) -> String {
    let t = |a, b| layout::tr(en, a, b);
    match error {
        "silence" => t("Nic jsem neslyšel. Je ve Windows vybraný správný mikrofon?", "I heard nothing. Is the right microphone selected in Windows?"),
        "microphone" => t("Mikrofon nejde otevřít. Zkontroluj ho a soukromí ve Windows.", "The microphone cannot be opened. Check it and the Windows privacy settings."),
        "network" => t("Stažení se nepovedlo. Zkontroluj připojení.", "The download failed. Check your connection."),
        "damaged" => t("Stažený soubor nesouhlasí, proto jsem ho smazal.", "The downloaded file did not match, so it was removed."),
        "cancelled" => "",
        _ => t("Řeč se nepodařilo přepsat.", "The speech could not be written down."),
    }
    .into()
}

#[test]
fn a_pause_ends_the_question() {
    let run = |levels: &[(f32, f32)]| {
        let mut ear = Ear::default();
        for (level, seconds) in levels {
            for _ in 0..(seconds / 0.05) as u32 {
                if ear.hear(*level, 0.05) {
                    return (ear.heard(), (ear.seconds * 10.).round() / 10.);
                }
            }
        }
        (ear.heard(), -1.)
    };
    // Short gaps between words belong to the question.
    let (heard, end) = run(&[(0.002, 1.), (0.08, 1.), (0.002, 1.8), (0.08, 1.), (0.002, 9.)]);
    assert!(heard && (7.2..7.6).contains(&end), "{end}");
    let (heard, end) = run(&[(0.002, 20.)]);
    assert!(!heard && end < 8.3, "{end}");
    assert!(!run(&[(0.002, 1.), (0.3, 0.1), (0.002, 20.)]).0);
    // Quiet voice over a humming room.
    assert!(run(&[(0.006, 2.), (0.03, 1.), (0.006, 9.)]).0);
    assert!(run(&[(0.1, 200.)]).1 <= 120.1);
    // Loud fan: it is not a word, and the pause after the question still counts.
    let (heard, end) = run(&[(0., 0.1), (0.025, 3.), (0.15, 1.), (0.025, 9.)]);
    assert!(heard && (6.4..6.9).contains(&end), "{end}");
    let (heard, end) = run(&[(0.025, 20.)]);
    assert!(!heard && end < 8.3, "{end}");
    // Somebody talks before the microphone is ready.
    assert!(run(&[(0.06, 1.), (0.002, 9.)]).0);
}
#[test]
fn a_download_stops_and_checks_its_size() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("model");
    let seen = std::cell::Cell::new(0);
    let show = |p| if let Phase::Download(n) = p { seen.set(n) };
    let run = |data: &mut dyn Read, alive| save(data, &file, &show, &AtomicBool::new(alive));
    assert_eq!(run(&mut std::io::empty(), true).unwrap(), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    run(&mut std::io::repeat(1).take(SIZE / 50), true).unwrap();
    assert!((1..=2).contains(&seen.get()));
    assert_eq!(run(&mut std::io::repeat(1), false).unwrap_err(), "cancelled");
}
#[test]
fn a_hidden_window_never_listens() {
    // No window has this handle.
    assert!(!visible(-2) && visible(0));
}
#[test]
fn notes_are_not_words() {
    assert_eq!(clean(" Öffne die Stoppuhr. [Musik]\n"), "Öffne die Stoppuhr.");
    assert_eq!(clean("[BLANK_AUDIO] (wind)"), "");
    assert_eq!(clean("ʕ ʕ ʔ"), "");
    assert_eq!(clean("Auf 20%.Ich will 3.5 GB in den U.S.A.!"), "Auf 20%. Ich will 3.5 GB in den U.S.A.!");
    assert_eq!(agreed("Open the store.", "Open the stopwatch and"), "Open the");
    assert_eq!(agreed("Set it to 20.", "Set it to 20% now"), "Set it to 20%");
    assert_eq!(agreed("", "Open"), "");
    assert_eq!((join("", "a"), join("a", "b"), join("a ", "b"), join("a", "")), ("a".into(), "a b".into(), "a b".into(), "a".into()));
}
#[test]
fn a_short_pause_closes_a_long_window() {
    let mut speech = Speech::default();
    let piece = [0.5; PIECE];
    let mut add = |seconds: f32, loud: bool| {
        for i in 1..=(seconds * 20.) as i32 {
            speech.add(&piece, loud, if loud { 0. } else { i as f32 / 20. });
        }
        speech.cut.map(|c| c as f32 / RATE as f32)
    };
    assert_eq!(add(5., true), None);
    assert_eq!(add(1., false), None);
    assert_eq!(add(4., true), None);
    assert_eq!(add(1., false), Some(10.5));
    speech = Speech::default();
    (0..700).for_each(|_| speech.add(&piece, true, 0.));
    assert_eq!(speech.cut, Some(FULL));
}
/// Loads the model into the folder in QUANT_SPEECH and writes down its recordings
/// as fast as somebody would say them: `cargo test -- --ignored --nocapture writes_down`.
#[test]
#[ignore = "Downloads the speech model"]
fn writes_down_recordings() {
    let folder = PathBuf::from(std::env::var_os("QUANT_SPEECH").unwrap());
    if !folder.join(MODEL).is_file() {
        download(&folder, &|_| {}, &AtomicBool::new(true)).unwrap();
    }
    let files = fs::read_dir(&folder).unwrap().flatten().map(|f| f.path());
    for file in files.filter(|f| f.extension().is_some_and(|e| e == "wav")) {
        let sound = engine::hidden(Command::new(engine::tools().join("ffmpeg.exe")))
            .args(["-v", "error", "-i"]).arg(&file)
            .args(["-ar", &RATE.to_string(), "-ac", "1", "-f", "f32le", "-"])
            .output().unwrap().stdout;
        let sound: Vec<f32> = sound.chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap())).collect();
        let speech = Mutex::new(Speech::default());
        let start = Instant::now();
        let shown = Mutex::new(String::new());
        println!("{}, {:.1} s", file.display(), sound.len() as f32 / RATE as f32);
        std::thread::scope(|scope| {
            let mut whisper = Whisper::start(&folder).unwrap();
            let (input, lines) = whisper.ends().unwrap();
            let writer = scope.spawn(|| write_down(input, lines, &speech, &|text| {
                println!("{:6.2}  {text}", start.elapsed().as_secs_f32());
                *shown.lock().unwrap() = text;
            }));
            let mut ear = Ear::default();
            for piece in sound.chunks_exact(PIECE) {
                let level = (piece.iter().map(|x| x * x).sum::<f32>() / PIECE as f32).sqrt();
                ear.hear(level, 0.05);
                speech.lock().unwrap().add(piece, ear.heard() && ear.quiet < 0.3, ear.quiet);
                std::thread::sleep(Duration::from_millis(50));
            }
            speech.lock().unwrap().over = true;
            let end = Instant::now();
            writer.join().unwrap().unwrap();
            println!("{:.2} s after the end", end.elapsed().as_secs_f32());
        });
        assert!(!shown.lock().unwrap().is_empty());
    }
}
