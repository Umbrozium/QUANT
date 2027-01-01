//! The stopwatch. It lives outside the window, so its shortcuts and the time on
//! the screen also work inside a game while QUANT is closed to the tray.
use super::*;
use layout::tr;

/// How the time on the screen looks and where it is.
#[derive(Clone, Copy, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct Look {
    pub on: bool,
    /// Height of the digits in pixels.
    pub size: u8,
    pub text: [u8; 3],
    pub back: [u8; 3],
    /// In percent.
    pub opacity: u8,
    /// Column and row on the display, 0 to 2 each.
    pub place: [u8; 2],
    pub monitor: u32,
}
impl Default for Look {
    fn default() -> Self {
        Self { on: false, size: 28, text: [255; 3], back: [16, 21, 25], opacity: 90, place: [1, 0], monitor: 0 }
    }
}
impl Look {
    pub fn ui(&mut self, ui: &mut Ui, en: bool) {
        let t = |a, b| tr(en, a, b);
        let hint = t("Jen když stopky běží nebo mají pauzu.", "Only while the stopwatch runs or is paused.");
        controls::setting(ui, &mut self.on, t("Čas na obrazovce", "Time on the screen"), hint, false);
        if !self.on {
            return;
        }
        ui.add_space(8.);
        self.screen(ui);
        controls::hint(ui, t("Klikni, kam má čas přijít.", "Click where the time should be."));
        let screens = if cfg!(test) { 1 } else { monitors().len() };
        if screens > 1 {
            let list: Vec<_> = (0..screens).map(|i| (i.to_string(), format!("{} {}", t("Displej", "Display"), i + 1))).collect();
            let mut chosen = self.monitor.to_string();
            controls::dropdown(ui, "watch-display", t("Displej", "Display"), &mut chosen, &list);
            self.monitor = chosen.parse().unwrap_or(0);
        }
        controls::number(ui, t("Velikost", "Size"), &mut self.size, 14, 90);
        controls::number(ui, t("Krytí v %", "Opacity in %"), &mut self.opacity, 20, 100);
        for (key, label, color) in [
            ("text", t("Barva textu", "Text colour"), &mut self.text),
            ("back", t("Barva pozadí", "Background colour"), &mut self.back),
        ] {
            let (_, area) = controls::row(ui, label, "", 60., false);
            ui.scope_builder(UiBuilder::new().max_rect(area), |ui| {
                ui.spacing_mut().interact_size = area.size();
                popup::color_button(ui, key, color);
            });
        }
    }
    /// A small display with nine places and a sample of the time.
    fn screen(&mut self, ui: &mut Ui) {
        let width = ui.available_width().min(if controls::compact(ui) { 210. } else { 320. });
        let row = ui.allocate_space(vec2(ui.available_width(), width * 9. / 16.)).1;
        let r = Rect::from_center_size(row.center(), vec2(width, row.height()));
        ui.painter().rect(r, 8, layout::FIELD, Stroke::new(1.0_f32, layout::LINE), StrokeKind::Inside);
        let cell = r.shrink(4.).size() / 3.;
        for place in (0..9u8).map(|i| [i % 3, i / 3]) {
            let min = r.min + vec2(4., 4.) + cell * vec2(place[0].into(), place[1].into());
            let area = Rect::from_min_size(min, cell).shrink(3.);
            let hit = ui
                .interact(area, ui.id().with(("watch-place", place)), Sense::click())
                .on_hover_cursor(CursorIcon::PointingHand);
            if hit.clicked() {
                self.place = place;
            }
            if self.place == place {
                continue;
            }
            let ink = if hit.hovered() || hit.has_focus() { layout::TEXT } else { layout::MUTED };
            ui.painter().circle_filled(area.center(), 3., ink);
        }
        let color = |[r, g, b]: [u8; 3]| Color32::from_rgb(r, g, b).gamma_multiply(f32::from(self.opacity) / 100.);
        let font = controls::font((f32::from(self.size) * 0.3).clamp(9., 24.), true);
        let sample = ui.painter().layout_no_wrap("01:23.45".into(), font, color(self.text));
        let size = sample.size() + vec2(12., 6.);
        let free = r.shrink(8.).size() - size;
        let at = r.min + vec2(8., 8.) + free * vec2(self.place[0].into(), self.place[1].into()) / 2.;
        ui.painter().rect_filled(Rect::from_min_size(at, size), 0, color(self.back));
        ui.painter().galley(at + vec2(6., 3.), sample, layout::TEXT);
    }
}

#[derive(Default, Clone)]
pub struct Watch {
    since: Option<Instant>,
    before: Duration,
    /// The total time at the end of each lap.
    laps: Vec<Duration>,
    /// Stopped for good: gone from the screen, and the next start begins at zero.
    ended: bool,
}
impl Watch {
    pub fn ended(&self) -> bool {
        self.ended
    }
    pub fn running(&self) -> bool {
        self.since.is_some()
    }
    pub fn at(&self, now: Instant) -> Duration {
        self.before + self.since.map_or(Duration::ZERO, |s| now.saturating_duration_since(s))
    }
    fn press(&mut self, key: Key, now: Instant) {
        if self.ended && matches!(key, Key::Toggle) {
            *self = Self::default();
        }
        let time = self.at(now);
        match key {
            Key::Stop => (self.since, self.before, self.ended) = (None, time, !time.is_zero()),
            Key::Toggle => match self.since {
                Some(_) => (self.since, self.before) = (None, time),
                None => self.since = Some(now),
            },
            Key::Lap if !time.is_zero() && !self.ended => self.laps.push(time),
            Key::Lap => {}
            Key::Reset => *self = Self::default(),
        }
    }
    /// Length of each lap and the total time at its end.
    pub fn laps(&self) -> Vec<(Duration, Duration)> {
        let starts = std::iter::once(&Duration::ZERO).chain(&self.laps);
        self.laps.iter().zip(starts).map(|(end, start)| (*end - *start, *end)).collect()
    }
}
#[derive(Clone, Copy)]
pub enum Key {
    Toggle,
    Lap,
    Reset,
    Stop,
}
struct Shared {
    watch: Watch,
    look: Option<Look>,
    en: bool,
    drawing: bool,
}
static SHARED: Mutex<Shared> = Mutex::new(Shared {
    watch: Watch { since: None, before: Duration::ZERO, laps: Vec::new(), ended: false },
    look: None,
    en: false,
    drawing: false,
});

pub fn now() -> Watch {
    SHARED.lock().unwrap().watch.clone()
}
pub fn configure(look: Look, en: bool) {
    let mut shared = SHARED.lock().unwrap();
    (shared.look, shared.en) = (Some(look), en);
    draw(&mut shared);
}
pub fn press(key: Key) {
    let mut shared = SHARED.lock().unwrap();
    shared.watch.press(key, Instant::now());
    draw(&mut shared);
}
pub fn text(d: Duration) -> String {
    let s = d.as_secs();
    let hours = if s >= 3600 { format!("{}:", s / 3600) } else { String::new() };
    format!("{hours}{:02}:{:02}.{:02}", s / 60 % 60, s % 60, d.subsec_millis() / 10)
}
/// The time and the last three laps. None when there is nothing to show.
fn label(shared: &Shared, now: Instant) -> Option<(String, Look)> {
    let look = shared.look.filter(|look| look.on)?;
    let time = shared.watch.at(now);
    // Right after the start the time is still zero.
    if time.is_zero() && !shared.watch.running() || shared.watch.ended {
        return None;
    }
    let mut out = text(time);
    for (i, (lap, _)) in shared.watch.laps().iter().enumerate().rev().take(3) {
        out += &format!("\n{} {}   {}", tr(shared.en, "Kolo", "Lap"), i + 1, text(*lap));
    }
    Some((out, look))
}
fn draw(shared: &mut Shared) {
    if shared.drawing || cfg!(test) || label(shared, Instant::now()).is_none() {
        return;
    }
    shared.drawing = true;
    std::thread::spawn(|| {
        let mut banner = overlay::Banner::new();
        loop {
            let ((label, look), running) = {
                let mut shared = SHARED.lock().unwrap();
                let Some(label) = label(&shared, Instant::now()) else {
                    shared.drawing = false;
                    return;
                };
                (label, shared.watch.running())
            };
            let screens = monitors();
            if let Some(&screen) = screens.get(look.monitor as usize).or_else(|| screens.first()) {
                banner.time(&label, &look, screen);
            }
            std::thread::sleep(Duration::from_millis(if running { 33 } else { 100 }));
        }
    });
}

#[test]
fn laps_pause_and_reset() {
    let start = Instant::now();
    let at = |s| start + Duration::from_secs(s);
    let mut w = Watch::default();
    w.press(Key::Lap, start);
    assert!(w.laps().is_empty());
    w.press(Key::Toggle, start);
    w.press(Key::Lap, at(10));
    w.press(Key::Toggle, at(12));
    // The pause does not count.
    w.press(Key::Toggle, at(100));
    w.press(Key::Lap, at(105));
    let s = Duration::from_secs;
    assert_eq!(w.laps(), [(s(10), s(10)), (s(7), s(17))]);
    let look = Look { on: true, ..Default::default() };
    let mut first = Shared { watch: Watch::default(), look: Some(look), en: true, drawing: false };
    first.watch.press(Key::Toggle, start);
    assert!(label(&first, start).is_some(), "the first moment starts the drawing");
    let mut shared = Shared { watch: w, look: Some(look), en: true, drawing: false };
    let shown = |shared: &Shared, now| label(shared, now).map(|(text, _)| text);
    assert_eq!(shown(&shared, at(106)).unwrap(), "00:18.00\nLap 2   00:07.00\nLap 1   00:10.00");
    // Paused stays on the screen, stopped does not. The result stays in QUANT.
    shared.watch.press(Key::Toggle, at(106));
    assert!(shown(&shared, at(200)).is_some());
    shared.watch.press(Key::Stop, at(200));
    assert_eq!(shown(&shared, at(200)), None);
    assert_eq!((shared.watch.at(at(300)), shared.watch.laps().len()), (s(18), 2));
    // Another start is a new measurement.
    shared.watch.press(Key::Toggle, at(300));
    assert_eq!(shown(&shared, at(301)).unwrap(), "00:01.00");
    shared.look = Some(Look::default());
    assert_eq!(shown(&shared, at(301)), None);
    shared.look = Some(look);
    shared.watch.press(Key::Reset, at(302));
    assert_eq!(shown(&shared, at(302)), None);
    // Nothing to stop at zero.
    shared.watch.press(Key::Stop, at(302));
    assert!(!shared.watch.ended());
}
#[test]
fn hours_only_when_needed() {
    assert_eq!(text(Duration::from_millis(61_230)), "01:01.23");
    assert_eq!(text(Duration::from_secs(3600 * 11 + 5)), "11:00:05.00");
}
/// Shows the real window for a moment: `cargo test -- --ignored stopwatch_on_screen`.
#[test]
#[ignore]
fn stopwatch_on_screen() {
    let mut banner = overlay::Banner::new();
    let look = Look { on: true, size: 40, text: [98, 235, 172], place: [2, 2], ..Default::default() };
    let mut shared = Shared { watch: Watch::default(), look: Some(look), en: true, drawing: false };
    // Usually hidden from recordings. Here a picture of it helps.
    unsafe { SetWindowDisplayAffinity(FindWindowW(windows_sys::w!("QUANTBanner"), std::ptr::null()), WDA_NONE) };
    let start = Instant::now();
    shared.watch.press(Key::Toggle, start);
    while start.elapsed() < Duration::from_secs(4) {
        if shared.watch.laps.len() < start.elapsed().as_secs() as usize {
            shared.watch.press(Key::Lap, Instant::now());
        }
        if let Some((label, look)) = label(&shared, Instant::now()) {
            banner.time(&label, &look, monitors()[0]);
        }
        std::thread::sleep(Duration::from_millis(33));
    }
}
/// Prints the processor time of the shown time and checks that drawing keeps no
/// GDI objects: `cargo test -- --ignored --nocapture stopwatch_cost`.
#[test]
#[ignore = "Shows the stopwatch on the screen for some seconds"]
fn stopwatch_cost() {
    use windows_sys::Win32::{
        Foundation::FILETIME,
        System::Threading::{GR_GDIOBJECTS, GetCurrentProcess, GetCurrentThread, GetGuiResources, GetThreadTimes},
    };
    let mut banner = overlay::Banner::new();
    let look = Look { on: true, ..Default::default() };
    let used = || unsafe {
        let mut t = [FILETIME::default(); 4];
        let [a, b, kernel, user] = &mut t;
        GetThreadTimes(GetCurrentThread(), a, b, kernel, user);
        [t[2], t[3]].iter().map(|t| f64::from(t.dwLowDateTime) / 10_000.).sum::<f64>()
    };
    let objects = || unsafe { GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS) };
    let mut count = 0;
    for (name, step) in [("running", 10), ("paused", 0)] {
        let before = used();
        for i in 0..1000u64 {
            banner.time(&text(Duration::from_millis(1000 + i * step)), &look, monitors()[0]);
            if i == 0 && step > 0 {
                count = objects();
            }
        }
        println!("{name}: {:.3} ms per step", (used() - before) / 1000.);
    }
    assert_eq!(objects(), count);
}
