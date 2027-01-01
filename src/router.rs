//! Sends the sound of an app or a microphone to more outputs, like cables on a
//! mixing desk. An app keeps its normal output and every line adds a copy, so
//! two apps can go to a virtual cable and still be heard in the headphones.
//! Virtual cables are drivers such as VB-CABLE. QUANT only uses installed ones.
use super::*;

#[derive(Serialize, Deserialize, Clone, PartialEq, Debug)]
#[serde(default)]
pub struct Line {
    /// `app:<name>` or `mic:<device>`. Empty while the user still picks.
    pub from: String,
    /// The output device.
    pub to: String,
    pub level: u32,
    pub on: bool,
}
impl Default for Line {
    fn default() -> Self {
        Self { from: String::new(), to: String::new(), level: 100, on: true }
    }
}
impl Line {
    pub fn complete(&self) -> bool {
        !self.from.is_empty() && !self.to.is_empty()
    }
}
#[derive(Clone, Copy, PartialEq, Debug)]
enum Status {
    Playing,
    /// The app does not run or plays nothing yet.
    Waiting,
    /// The app already plays on that output. A copy would only be an echo.
    Same,
    /// The microphone is the other end of the same cable, so the sound would circle forever.
    Loop,
    Failed,
}
#[derive(Clone, Default, PartialEq)]
pub struct Choices {
    pub sources: Vec<(String, String)>,
    pub outputs: Vec<(String, String)>,
}
#[derive(Default)]
struct Shared {
    lines: Vec<Line>,
    status: Vec<((String, String), Status)>,
    choices: Choices,
    /// The page is open and needs fresh lists.
    seen: Option<Instant>,
    running: bool,
}
static SHARED: Mutex<Option<Shared>> = Mutex::new(None);
fn shared<T>(work: impl FnOnce(&mut Shared) -> T) -> T {
    work(SHARED.lock().unwrap().get_or_insert_default())
}
/// Lines that can work: both ends are picked and each pair counts once.
fn usable(lines: &[Line]) -> Vec<Line> {
    let mut out: Vec<Line> = Vec::new();
    for line in lines {
        let twice = out.iter().any(|l| l.from == line.from && l.to == line.to);
        if line.on && line.complete() && !twice {
            out.push(line.clone());
        }
    }
    out
}
pub fn configure(app: &AppHandle, lines: &[Line]) {
    if app.hwnd == 0 {
        return;
    }
    let start = shared(|s| {
        s.lines = usable(lines);
        let start = !s.running && (!s.lines.is_empty() || open(s));
        s.running |= start;
        start
    });
    if start {
        let quit = app.quit.clone();
        thread::spawn(move || {
            // Windows may still start its audio service, or restart it later.
            while run(&quit).is_err() {
                shared(|s| s.status = s.lines.iter().map(|l| ((l.from.clone(), l.to.clone()), Status::Failed)).collect());
                thread::sleep(Duration::from_secs(2));
            }
        });
    }
}
fn open(s: &Shared) -> bool {
    s.seen.is_some_and(|t| t.elapsed() < Duration::from_secs(3))
}

struct Cable {
    line: Line,
    /// The app process this cable listens to.
    pid: Option<u32>,
    live: Arc<AtomicBool>,
    level: Arc<AtomicU32>,
    worker: thread::JoinHandle<bool>,
}
impl Drop for Cable {
    fn drop(&mut self) {
        self.live.store(false, SeqCst)
    }
}
impl Cable {
    fn plug(line: &Line, pid: Option<u32>) -> Self {
        let live = Arc::new(AtomicBool::new(true));
        let level = Arc::new(AtomicU32::new(line.level));
        let (active, gain, line_) = (live.clone(), level.clone(), line.clone());
        let worker = thread::spawn(move || {
            let peak = AtomicU32::new(0);
            let source = Source::Microphone(&active, &gain, &peak, sound::MicGain::new(0.));
            match pid {
                Some(pid) => copy_app(pid, &line_.to, source).is_ok(),
                None => listen(line_.from.trim_start_matches("mic:"), &line_.to, source).is_ok(),
            }
        });
        Self { line: line.clone(), pid, live, level, worker }
    }
}
fn copy_app(pid: u32, output: &str, source: Source) -> Res<()> {
    let _com = Apartment::open()?;
    let output = DeviceEnumerator::new()?.get_device(output)?;
    relay(wasapi::AudioClient::new_application_loopback_client(pid, true)?, &output, source)
}

/// The first process of an app. Browsers play from a child of it.
fn root(all: &HashMap<u32, (String, u32)>, mut pid: u32) -> Option<u32> {
    let name = &all.get(&pid)?.0;
    for _ in 0..64 {
        match all.get(&pid).and_then(|(_, parent)| Some((*parent, all.get(parent)?))) {
            Some((parent, (other, _))) if other == name && parent != pid => pid = parent,
            _ => break,
        }
    }
    Some(pid)
}
struct Playing {
    name: String,
    pid: u32,
    output: String,
    /// Sound runs right now. A paused app keeps a silent session.
    active: bool,
}
fn devices(api: &DeviceEnumerator, direction: Direction) -> Res<Vec<Device>> {
    let list = api.get_device_collection(direction)?;
    Ok((0..list.get_nbr_devices()?).filter_map(|i| list.get_device_at_index(i).ok()).collect())
}
/// App name and first process of each process with sound. The list of all
/// processes is the slow part, so it is read only when a new one shows up.
#[derive(Default)]
struct Owners {
    known: HashMap<u32, Option<(String, u32)>>,
    read: Option<Instant>,
}
impl Owners {
    fn update(&mut self, pids: &[u32], all: impl FnOnce() -> HashMap<u32, (String, u32)>) {
        // Windows gives numbers of ended processes to new ones, so look again now and then.
        let old = self.read.is_none_or(|t| t.elapsed() > Duration::from_secs(20));
        if pids.is_empty() || !old && pids.iter().all(|pid| self.known.contains_key(pid)) {
            return;
        }
        let all = all();
        self.known = pids.iter().map(|&pid| (pid, root(&all, pid).map(|first| (all[&first].0.clone(), first)))).collect();
        self.read = Some(Instant::now());
    }
}
fn playing(outputs: &[Device], owners: &mut Owners) -> Vec<Playing> {
    let mut found = Vec::new();
    for device in outputs {
        let Ok(output) = device.get_id() else { continue };
        for session in sessions(device).unwrap_or_default() {
            // 0 stands for the Windows system sounds.
            if session.pid != 0 {
                let active = unsafe { session.info.GetState() }.ok() == Some(AudioSessionStateActive);
                found.push((session.pid, output.clone(), active));
            }
        }
    }
    owners.update(&found.iter().map(|f| f.0).collect::<Vec<_>>(), processes);
    let owned = |(pid, output, active)| {
        let (name, pid) = owners.known.get(&pid)?.clone()?;
        Some(Playing { name, pid, output, active })
    };
    found.into_iter().filter_map(owned).collect()
}
/// What to do with an app line: the process to copy, or why there is none.
/// A running copy keeps its process while no other one of the app makes sound.
fn pick(name: &str, to: &str, apps: &[Playing], now: Option<u32>) -> std::result::Result<u32, Status> {
    let own: Vec<_> = apps.iter().filter(|a| a.name.eq_ignore_ascii_case(name)).collect();
    // An app that has moved to another output leaves a silent session behind.
    let sounding = own.iter().any(|a| a.active);
    let mut own = own.into_iter().filter(|a| a.active || !sounding).peekable();
    let first = own.peek().ok_or(Status::Waiting)?.pid;
    let (mut same, mut kept) = (false, false);
    for app in own {
        same |= app.output == to;
        kept |= Some(app.pid) == now;
    }
    if same { Err(Status::Same) } else { Ok(now.filter(|_| kept).unwrap_or(first)) }
}
/// Whether an output and a microphone are the two ends of one virtual cable,
/// such as "CABLE Input (…)" and "CABLE Output (…)".
fn same_cable(output: &str, mic: &str) -> bool {
    let end = |name: &str| {
        let name = name.to_lowercase();
        let (label, driver) = name.split_once('(').unwrap_or((&name, ""));
        let cut = [" in", " out"].iter().filter_map(|v| label.find(v)).min().unwrap_or(label.len());
        (label[..cut].trim().to_owned(), driver.to_owned())
    };
    is_cable(output) && is_cable(mic) && end(output) == end(mic)
}
fn choices(outputs: &[Device], mics: &[Device], apps: &[Playing]) -> Choices {
    let named = |list: &[Device], prefix: &str| -> Vec<_> {
        list.iter().filter_map(|d| Some((format!("{prefix}{}", d.get_id().ok()?), d.get_friendlyname().ok()?))).collect()
    };
    let mut sources: Vec<_> = apps.iter().map(|a| (format!("app:{}", a.name), a.name.clone())).collect();
    sources.sort_by_key(|(_, name)| name.to_lowercase());
    sources.dedup();
    sources.extend(named(mics, "mic:"));
    Choices { sources, outputs: named(outputs, "") }
}
fn run(quit: &AtomicBool) -> Res<()> {
    let _com = Apartment::open()?;
    let api = DeviceEnumerator::new()?;
    let mut cables: Vec<Cable> = Vec::new();
    let mut failed: HashMap<(String, String), Instant> = HashMap::new();
    let mut owners = Owners::default();
    // Names are slow to read and never change for an ID.
    let mut names: HashMap<String, String> = HashMap::new();
    while !quit.load(SeqCst) {
        // Ends together with the last line, so the next one starts a new thread.
        let work = shared(|s| {
            s.running = !s.lines.is_empty() || open(s);
            s.running.then(|| (s.lines.clone(), open(s)))
        });
        let Some((lines, page)) = work else { break };
        // Microphone lines alone need no look at every app.
        let watch = page || lines.iter().any(|l| l.from.starts_with("app:"));
        let outputs = if watch { devices(&api, Direction::Render)? } else { vec![] };
        let apps = playing(&outputs, &mut owners);
        cables.retain(|c| {
            let line = lines.iter().find(|l| l.from == c.line.from && l.to == c.line.to);
            if let Some(line) = line {
                c.level.store(line.level.min(100), SeqCst);
            }
            // The same app after a restart has a new process.
            line.is_some() && c.pid.is_none_or(|pid| apps.iter().any(|a| a.pid == pid))
        });
        let mut status = Vec::new();
        for line in &lines {
            let key = (line.from.clone(), line.to.clone());
            let at = cables.iter().position(|c| c.line.from == line.from && c.line.to == line.to);
            let target = match line.from.strip_prefix("app:") {
                Some(name) => pick(name, &line.to, &apps, at.and_then(|at| cables[at].pid)).map(Some),
                None => {
                    let mut name = |id: &str| {
                        if !names.contains_key(id) {
                            names.insert(id.into(), api.get_device(id).and_then(|d| d.get_friendlyname()).ok()?);
                        }
                        names.get(id).cloned()
                    };
                    let ends = name(&line.to).zip(name(line.from.trim_start_matches("mic:")));
                    if ends.is_some_and(|(to, mic)| same_cable(&to, &mic)) { Err(Status::Loop) } else { Ok(None) }
                }
            };
            // Another process of the app makes the sound now.
            let at = match (&target, at) {
                (Ok(pid), Some(at)) if cables[at].pid != *pid => {
                    cables.swap_remove(at);
                    None
                }
                _ => at,
            };
            let now = match (target, at) {
                (Err(why), _) => {
                    if let Some(at) = at {
                        cables.swap_remove(at);
                    }
                    why
                }
                (Ok(_), Some(at)) if !cables[at].worker.is_finished() => Status::Playing,
                (Ok(pid), at) => {
                    if let Some(at) = at {
                        cables.swap_remove(at);
                        failed.insert(key.clone(), Instant::now());
                    }
                    // An unplugged device is tried again, but not all the time.
                    if failed.get(&key).is_none_or(|t| t.elapsed() > Duration::from_secs(4)) {
                        cables.push(Cable::plug(line, pid));
                        if failed.contains_key(&key) { Status::Failed } else { Status::Playing }
                    } else {
                        Status::Failed
                    }
                }
            };
            if now == Status::Playing {
                failed.remove(&key);
            }
            status.push((key, now));
        }
        let mics = if page { devices(&api, Direction::Capture)? } else { vec![] };
        shared(|s| {
            s.status = status;
            if page {
                s.choices = choices(&outputs, &mics, &apps);
            }
        });
        thread::sleep(Duration::from_millis(if page { 500 } else { 1500 }));
    }
    Ok(())
}

/// What is available now. Keeps the lists fresh while a page asks for them.
pub fn look(app: &AppHandle, lines: &[Line]) -> Choices {
    let choices = shared(|s| {
        s.seen = Some(Instant::now());
        s.choices.clone()
    });
    configure(app, lines);
    choices
}
pub fn ui(ui: &mut Ui, en: bool, app: &AppHandle, lines: &mut Vec<Line>) {
    let t = |a, b| tr(en, a, b);
    let small = controls::compact(ui);
    let choices = look(app, lines);
    let status = shared(|s| s.status.clone());
    if app.hwnd != 0 {
        ui.ctx().request_repaint_after(Duration::from_millis(500));
    }
    controls::hint(
        ui,
        t(
            "Linka pošle zvuk aplikace nebo mikrofonu ještě na jedno místo. Tam, kde hraje teď, hraje dál.",
            "A line sends the sound of an app or microphone to one more place. It keeps playing where it plays now.",
        ),
    );
    let cable = choices.outputs.iter().find(|(_, name)| is_cable(name));
    let mut remove = None;
    for (i, line) in lines.iter_mut().enumerate() {
        ui.push_id(i, |ui| {
            if ends(ui, line, &choices, en) {
                remove = Some(i);
            }
            controls::number(ui, t("Hlasitost (%)", "Volume (%)"), &mut line.level, 0, 100);
            let now = status.iter().find(|(key, _)| key.0 == line.from && key.1 == line.to).map(|s| s.1);
            let text = sentence(line, now, &name(&choices.sources, &line.from, en), &name(&choices.outputs, &line.to, en), en);
            controls::setting(ui, &mut line.on, t("Zapnuto", "On"), &text, false);
            ui.add_space(if small { 4. } else { 10. });
        });
    }
    if let Some(i) = remove {
        lines.remove(i);
    }
    // The other end of the cable is a microphone for other programs.
    if let Some((_, name)) = cable.filter(|(id, _)| lines.iter().any(|l| l.to == *id)) {
        ui.colored_label(layout::TEXT, format!("{} {}.", t("Poslední krok: v Discordu nebo OBS vyber jako mikrofon", "Last step: in Discord or OBS choose this as the microphone:"), other_end(name)));
        ui.add_space(6.);
    }
    if layout::action_cell(ui, t("+ Přidat linku", "+ Add line"), false) && lines.len() < 16 {
        lines.push(Line::default());
    }
    if let Some((id, _)) = cable {
        // Music and voice together for the others in a call.
        let has = |prefix: &str| lines.iter().any(|l| l.to == *id && l.from.starts_with(prefix));
        if !(has("app:") && has("mic:")) && layout::action_cell(ui, t("Ostatní v hovoru mají slyšet mou hudbu", "Others in a call should hear my music"), lines.is_empty()) {
            for prefix in ["app:", "mic:"] {
                if !lines.iter().any(|l| l.to == *id && l.from.starts_with(prefix)) {
                    let from = music(&choices.sources, prefix).unwrap_or_default();
                    lines.push(Line { from, to: id.clone(), ..Default::default() });
                }
            }
        }
    } else if !choices.outputs.is_empty() {
        ui.add_space(8.);
        ui.label(RichText::new(t("Zvuk do Discordu nebo OBS", "Sound into Discord or OBS")).strong());
        controls::hint(
            ui,
            t(
                "K tomu je potřeba virtuální kabel. Je to ovladač Windows, který QUANT nesmí přibalit. VB-CABLE je zdarma:",
                "This needs a virtual cable. It is a Windows driver that QUANT may not include. VB-CABLE is free:",
            ),
        );
        for step in [
            t("1.  Stáhni VB-CABLE a rozbal ho.", "1.  Download VB-CABLE and unpack it."),
            t("2.  Spusť VBCABLE_Setup_x64 jako správce a restartuj počítač.", "2.  Run VBCABLE_Setup_x64 as administrator and restart the PC."),
            t("3.  Vrať se sem. QUANT kabel najde sám.", "3.  Come back here. QUANT finds the cable on its own."),
        ] {
            ui.label(step);
        }
        ui.add_space(4.);
        if layout::action_cell(ui, t("Otevřít stránku VB-CABLE", "Open the VB-CABLE page"), false) {
            ui.ctx().open_url(OpenUrl::new_tab("https://vb-audio.com/Cable/"));
        }
    }
}
/// A saved app or device stays readable while it is away.
fn name(known: &[(String, String)], value: &str, en: bool) -> String {
    let found = known.iter().find(|(id, _)| id == value).map(|(_, name)| name.clone());
    found.unwrap_or_else(|| value.strip_prefix("app:").unwrap_or(tr(en, "Odpojené zařízení", "Disconnected device")).into())
}
/// Lets the user choose where a line starts and ends. Returns true to remove it.
pub fn ends(ui: &mut Ui, line: &mut Line, choices: &Choices, en: bool) -> bool {
    let t = |a, b| tr(en, a, b);
    let height = if controls::compact(ui) { 32. } else { 40. };
    let r = ui.allocate_space(vec2(ui.available_width(), height + 18.)).1;
    let cross = Rect::from_min_max(pos2(r.right() - 28., r.top() + 18.), r.max);
    let half = (cross.left() - r.left() - 34.) / 2.;
    let from = Rect::from_min_size(pos2(r.left(), cross.top()), vec2(half, height));
    let to = from.translate(vec2(half + 26., 0.));
    for (area, title) in [
        (from, t("VSTUP: zvuk z", "INPUT: sound from")),
        (to, t("VÝSTUP: hraje i na", "OUTPUT: also plays on")),
    ] {
        ui.painter().text(area.left_top() - vec2(0., 4.), Align2::LEFT_BOTTOM, title, font(11., true), MUTED);
    }
    let mut sources: Vec<_> = choices.sources.iter().map(|(id, name)| (id.clone(), described(id, name, en))).collect();
    let mut outputs = choices.outputs.clone();
    for (list, known, value) in [(&mut sources, &choices.sources, &line.from), (&mut outputs, &choices.outputs, &line.to)] {
        if value.is_empty() {
            list.insert(0, (String::new(), t("Vybrat…", "Choose…").into()));
        } else if !list.iter().any(|(id, _)| id == value) {
            list.push((value.clone(), described(value, &name(known, value, en), en)));
        }
    }
    controls::combo(ui, from, "from", t("Odkud", "From"), &mut line.from, &sources);
    controls::combo(ui, to, "to", t("Kam", "To"), &mut line.to, &outputs);
    ui.painter().text(pos2(from.right() + 13., from.center().y), Align2::CENTER_CENTER, "→", font(15., false), MUTED);
    controls::choice(ui, cross, "×", false).on_hover_text(t("Odebrat linku", "Remove line")).clicked()
}
fn is_cable(name: &str) -> bool {
    ["cable", "voicemeeter", "virtual"].iter().any(|v| name.to_lowercase().contains(v))
}
/// What goes into "CABLE Input" comes out of the microphone "CABLE Output".
fn other_end(name: &str) -> String {
    name.replace("Input", "Output")
}
/// "App · Discord" and "Microphone · …" keep the two kinds of sources apart.
fn described(id: &str, name: &str, en: bool) -> String {
    match id.split_once(':') {
        Some(("app", _)) => format!("{} · {name}", tr(en, "Aplikace", "App")),
        Some(("mic", _)) if ["mic", "mik"].iter().any(|v| name.to_lowercase().starts_with(v)) => name.into(),
        Some(("mic", _)) => format!("{} · {name}", tr(en, "Mikrofon", "Microphone")),
        _ => name.into(),
    }
}
/// Says in one sentence what the line does right now.
fn sentence(line: &Line, status: Option<Status>, from: &str, to: &str, en: bool) -> String {
    let t = |a, b| tr(en, a, b);
    match status {
        _ if line.from.is_empty() => t("Vyber vlevo, čí zvuk chceš poslat.", "Choose on the left whose sound to send.").into(),
        _ if line.to.is_empty() => format!("{} {from}.", t("Vyber vpravo, kde má ještě hrát", "Choose on the right where to also play")),
        _ if !line.on => t("Vypnuto", "Off").into(),
        Some(Status::Playing) => format!("{from} {} {to}.", t("teď hraje i na", "now also plays on")),
        Some(Status::Same) => format!("{from} {} {to}. {}", t("už hraje na", "already plays on"), t("Vyber jiný výstup.", "Choose another output.")),
        Some(Status::Loop) => t("Oba konce patří stejnému kabelu, zvuk by kroužil dokola. Vyber jiný výstup.", "Both ends belong to the same cable, so the sound would go round in circles. Choose another output.").into(),
        Some(Status::Failed) => format!("{to} {}", t("není dostupné. Zkouším to znovu.", "is unavailable. Trying again.")),
        _ => format!("{} {from}…", t("Čekám na zvuk z", "Waiting for sound from")),
    }
}
/// A music player if one is running, or else the first microphone or nothing.
fn music(sources: &[(String, String)], prefix: &str) -> Option<String> {
    let players = ["spotify", "music", "tidal", "deezer", "vlc", "foobar2000", "winamp"];
    let mut list = sources.iter().filter(|(id, name)| id.starts_with(prefix) && !is_cable(name));
    let found = match prefix {
        "app:" => list.find(|(_, name)| players.iter().any(|p| name.to_lowercase().contains(p))),
        _ => list.next(),
    };
    found.map(|(id, _)| id.clone())
}
#[cfg(test)]
pub fn demo() -> Vec<Line> {
    shared(|s| {
        s.choices = Choices {
            sources: vec![("app:Spotify".into(), "Spotify".into()), ("mic:m".into(), "Microphone (Shure MV7)".into())],
            outputs: vec![("h".into(), "Headphones".into()), ("c".into(), "CABLE Input (VB-Audio)".into())],
        };
        s.status = vec![(("app:Spotify".into(), "c".into()), Status::Playing)];
    });
    vec![
        Line { from: "app:Spotify".into(), to: "c".into(), level: 60, on: true },
        Line { from: "mic:m".into(), to: "c".into(), ..Default::default() },
    ]
}

#[test]
fn a_call_gets_music_and_voice() {
    let list = [("app:Discord", "Discord"), ("app:Spotify", "Spotify"), ("mic:c", "CABLE Output (VB-Audio)"), ("mic:m", "Shure")]
        .map(|(id, name)| (id.to_owned(), name.to_owned()));
    // Never the call itself, and never the cable into itself.
    assert_eq!(music(&list, "app:").as_deref(), Some("app:Spotify"));
    assert_eq!(music(&list, "mic:").as_deref(), Some("mic:m"));
    assert_eq!(music(&list[..1], "app:"), None);
    assert_eq!(other_end("CABLE Input (VB-Audio Virtual Cable)"), "CABLE Output (VB-Audio Virtual Cable)");
}
#[test]
fn the_status_names_both_ends() {
    let line = Line { from: "app:Discord".into(), to: "h".into(), ..Default::default() };
    let say = |line: &Line, status| sentence(line, status, "Discord", "Headphones", true);
    assert_eq!(say(&line, Some(Status::Same)), "Discord already plays on Headphones. Choose another output.");
    assert_eq!(say(&line, Some(Status::Playing)), "Discord now also plays on Headphones.");
    assert_eq!(say(&Line { to: String::new(), ..line }, None), "Choose on the right where to also play Discord.");
}
#[test]
fn only_complete_lines_run() {
    let line = |from: &str, to: &str, on| Line { from: from.into(), to: to.into(), on, level: 50 };
    let lines = [line("app:a", "x", true), line("app:a", "x", true), line("app:a", "", true), line("mic:m", "x", false), line("mic:m", "y", true)];
    assert_eq!(usable(&lines), [lines[0].clone(), lines[4].clone()]);
}
#[test]
fn finds_the_app_behind_a_child_process() {
    let all = HashMap::from([
        (1, ("explorer".to_owned(), 0)),
        (10, ("chrome".to_owned(), 1)),
        (11, ("chrome".to_owned(), 10)),
        (12, ("chrome".to_owned(), 11)),
        (20, ("odd".to_owned(), 20)),
    ]);
    assert_eq!((root(&all, 12), root(&all, 20), root(&all, 99)), (Some(10), Some(20), None));
    let apps = [Playing { name: "chrome".into(), pid: 10, output: "phones".into(), active: true }];
    assert_eq!(pick("Chrome", "cable", &apps, None), Ok(10));
    assert_eq!(pick("chrome", "phones", &apps, None), Err(Status::Same));
    assert_eq!(pick("spotify", "cable", &apps, None), Err(Status::Waiting));
}
#[test]
fn copies_the_process_that_makes_the_sound() {
    let app = |pid, output: &str, active| Playing { name: "vlc".into(), pid, output: output.into(), active };
    // Two windows of a player, the first one is paused.
    let apps = [app(1, "phones", false), app(2, "phones", true)];
    assert_eq!(pick("vlc", "cable", &apps, Some(1)), Ok(2));
    // A pause does not move a running copy.
    let apps = [app(1, "phones", false), app(2, "phones", false)];
    assert_eq!(pick("vlc", "cable", &apps, Some(2)), Ok(2));
    // The app has moved from the cable to the headphones.
    let apps = [app(1, "cable", false), app(1, "phones", true)];
    assert_eq!(pick("vlc", "cable", &apps, None), Ok(1));
}
#[test]
fn a_cable_never_feeds_itself() {
    for (output, mic, same) in [
        ("CABLE Input (VB-Audio Virtual Cable)", "CABLE Output (VB-Audio Virtual Cable)", true),
        ("CABLE In 16 Ch (VB-Audio Virtual Cable)", "CABLE Output (VB-Audio Virtual Cable)", true),
        ("Line 1 (Virtual Audio Cable)", "Line 1 (Virtual Audio Cable)", true),
        ("Line 2 (Virtual Audio Cable)", "Line 1 (Virtual Audio Cable)", false),
        ("CABLE-A Input (VB-Audio Cable A)", "CABLE-B Output (VB-Audio Cable B)", false),
        ("Headphones (USB Headset)", "Microphone (USB Headset)", false),
    ] {
        assert_eq!(same_cable(output, mic), same, "{output} {mic}");
    }
}
#[test]
fn processes_are_listed_only_for_new_sounds() {
    let all = || HashMap::from([(1, ("vlc".to_owned(), 0)), (2, ("vlc".to_owned(), 1))]);
    let mut owners = Owners::default();
    owners.update(&[], || panic!("nothing plays"));
    owners.update(&[2, 9], all);
    assert_eq!((&owners.known[&2], &owners.known[&9]), (&Some(("vlc".into(), 1)), &None));
    owners.update(&[2], || panic!("already known"));
    owners.update(&[1], all);
    assert_eq!(owners.known.len(), 1);
}
/// Measures one round of the watcher with lines, without any stream.
#[test]
#[ignore = "Timing on the real audio devices"]
fn one_round() {
    let _com = Apartment::open().unwrap();
    let api = DeviceEnumerator::new().unwrap();
    let part = |name: &str, work: &dyn Fn()| {
        let start = Instant::now();
        (0..20).for_each(|_| work());
        println!("{name}: {:?}", start.elapsed() / 20);
    };
    part("processes", &|| drop(processes()));
    part("devices", &|| drop(devices(&api, Direction::Render).unwrap()));
    part("apps", &|| drop(playing(&devices(&api, Direction::Render).unwrap(), &mut Owners::default())));
    let owners = std::cell::RefCell::new(Owners::default());
    part("apps again", &|| drop(playing(&devices(&api, Direction::Render).unwrap(), &mut owners.borrow_mut())));
}
/// Needs a microphone and an output. Stays silent: the volume is 0.
#[test]
#[ignore]
fn live_line() {
    let (mic, out) = {
        let _com = Apartment::open().unwrap();
        let api = DeviceEnumerator::new().unwrap();
        let id = |d| api.get_default_device(d).unwrap().get_id().unwrap();
        (id(Direction::Capture), id(Direction::Render))
    };
    let quit = Arc::new(AtomicBool::new(false));
    let lines = vec![
        Line { from: format!("mic:{mic}"), to: out.clone(), level: 0, on: true },
        Line { from: format!("mic:{mic}"), to: "gone".into(), level: 0, on: true },
        Line { from: "app:no such app".into(), to: out, level: 0, on: true },
    ];
    shared(|s| (s.lines, s.seen) = (lines, Some(Instant::now())));
    let stop = quit.clone();
    let worker = thread::spawn(move || run(&stop).is_ok());
    thread::sleep(Duration::from_millis(2600));
    let (status, choices) = shared(|s| (s.status.iter().map(|s| s.1).collect::<Vec<_>>(), s.choices.clone()));
    println!("{status:?} {:?}", choices.sources.iter().map(|s| &s.1).collect::<Vec<_>>());
    quit.store(true, SeqCst);
    assert!(worker.join().unwrap());
    assert_eq!(status, [Status::Playing, Status::Failed, Status::Waiting]);
}
