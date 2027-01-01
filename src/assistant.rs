//! Answers quick questions and prepares actions on this PC. The model only
//! picks from the short list in `Action`. Everything that changes something
//! outside the QUANT window waits for a click on "Do it".
use super::*;
use layout::{MUTED, RED, TEXT, action_cell, tr};
use dictation::Phase;
use mixer::router::{self, Choices, Line};
use std::io::Write as _;

/// Kilo answers without an account for its free models only:
/// https://kilo.ai/docs/gateway/authentication
const FREE: &str = "https://ai-gateway.kilo.ai/api/v1";
const MODELS: [&str; 2] = ["kilo-auto/free", "nvidia/nemotron-3.5-super-vl:free"];
/// How many earlier messages go along with a question.
const MEMORY: usize = 8;
/// Longest question in characters.
const LIMIT: usize = 1000;

#[derive(Serialize, Deserialize, Clone, PartialEq)]
#[serde(default)]
pub struct Settings {
    /// The user agreed to send questions to the service.
    agreed: bool,
    /// "free", "local" for a model on this PC, or a service from accounts.rs.
    service: String,
    url: String,
    model: String,
    /// The chosen model of each account.
    models: HashMap<String, String>,
}
impl Default for Settings {
    fn default() -> Self {
        Self { agreed: false, service: "free".into(), url: "http://localhost:11434/v1".into(), model: "qwen3:8b".into(), models: HashMap::new() }
    }
}
#[derive(Clone, PartialEq, Debug)]
enum Action {
    /// Position in the tool list.
    Tool(usize),
    /// The user fills in an end that is still empty.
    Connect(Line),
    Disconnect(Line, String),
    /// A shortcut from the Start menu.
    Launch(PathBuf),
    /// Open windows of one program. They are asked to close, never killed.
    Close(Vec<Open>),
    Website(String),
    Volume(u32),
    Media(&'static str),
}
impl Action {
    fn label(&self, known: &Choices, en: bool) -> String {
        let t = |a, b| tr(en, a, b);
        match self {
            Self::Tool(_) => String::new(),
            Self::Connect(line) if line.complete() => format!("{} {} ({} %)", t("Propojit", "Connect"), title(line, known), line.level),
            Self::Connect(_) => t("Vyber odkud a kam:", "Choose where the sound comes from and where it goes:").into(),
            Self::Disconnect(_, name) => format!("{} {name}", t("Odpojit", "Disconnect")),
            Self::Launch(path) => format!("{} {}", t("Spustit", "Start"), stem(path)),
            Self::Close(windows) => {
                let names: Vec<_> = windows.iter().map(|w| w.title.chars().take(60).collect::<String>()).collect();
                format!("{} {}", t("Zavřít", "Close"), names.join(", "))
            }
            Self::Website(url) => format!("{} {url}", t("Otevřít", "Open")),
            Self::Volume(level) => format!("{} {level} %", t("Hlasitost Windows na", "Set Windows volume to")),
            Self::Media("play") => t("Přehrát nebo pozastavit", "Play or pause").into(),
            Self::Media("next") => t("Další skladba", "Next track").into(),
            Self::Media(_) => t("Předchozí skladba", "Previous track").into(),
        }
    }
}
/// A window that was open when the answer came.
#[derive(Clone, PartialEq, Debug)]
struct Open {
    window: usize,
    pid: u32,
    /// Program name without the extension.
    exe: String,
    title: String,
}
struct Message {
    user: bool,
    text: String,
}
#[derive(Deserialize, Default)]
#[serde(default)]
struct Reply {
    text: String,
    calls: Vec<Call>,
    error: String,
    /// The Start menu, read in the background if a program should start.
    #[serde(skip)]
    programs: Vec<PathBuf>,
    /// The open windows, read if a program should close. They stay on this PC.
    #[serde(skip)]
    windows: Vec<Open>,
}
#[derive(Deserialize)]
struct Call {
    name: String,
    args: V,
}
#[derive(Default)]
pub struct Panel {
    question: String,
    chat: Vec<Message>,
    /// Messages before this one were meant for another service and stay here.
    since: usize,
    waiting: Option<mpsc::Receiver<Reply>>,
    planned: Vec<Action>,
    /// Confirmed actions that still run. Tells whether all of them worked.
    doing: Option<mpsc::Receiver<bool>>,
    failed: String,
    options: bool,
    // from accounts.rs: connects an account
    form: accounts::Form,
    // from dictation.rs: listens to a spoken question
    speech: Option<dictation::Job>,
    /// The text that was in the field before the user started to talk.
    before: String,
    /// The user pressed Send while talking. The question goes out with its last words.
    send: bool,
    /// The offer to download the speech model is open.
    offer: bool,
    shown: bool,
}

fn stem(path: &Path) -> String {
    path.file_stem().unwrap_or_default().to_string_lossy().into()
}
fn schema(name: &str, about: &str, fields: V, required: &[&str]) -> V {
    json!({"type":"function","function":{"name":name,"description":about,"parameters":{
        "type":"object","properties":fields,"required":required}}})
}
fn tools(items: &[V], known: &Choices) -> V {
    let ids: Vec<_> = items.iter().filter_map(|i| i["id"].as_str()).collect();
    let names = |list: &[(String, String)]| list.iter().map(|(_, name)| name.clone()).collect::<Vec<_>>();
    // Services refuse a list that is empty or names something twice.
    let mut outputs = names(&known.outputs);
    outputs.sort();
    outputs.dedup();
    let to = if outputs.is_empty() { json!({"type":"string"}) } else { json!({"type":"string","enum":outputs}) };
    let from = json!({"type":"string","description":format!("App or microphone. Playing or connected now: {}", names(&known.sources).join(", "))});
    json!([
        schema("open_tool", "Open a tool inside QUANT", json!({"id":{"type":"string","enum":ids}}), &["id"]),
        schema(
            "connect_sound",
            "Create a sound line: copy the sound of one app or microphone to one more output. The app keeps playing on its normal output too. Call once per pair. Leave out from or to if the user did not name it, then the user picks it from a list here in the chat.",
            json!({"from":from,"to":to,"volume":{"type":"integer","minimum":0,"maximum":100}}),
            &[],
        ),
        schema("disconnect_sound", "Remove such a copy", json!({"from":from,"to":to}), &["from", "to"]),
        schema("open_app", "Start a program installed on this PC", json!({"name":{"type":"string"}}), &["name"]),
        schema("close_app", "Close the windows of a program that is open on this PC, like a click on X", json!({"name":{"type":"string","description":"Name of the program in English, such as Notepad"}}), &["name"]),
        schema("open_website", "Open a web page in the browser", json!({"url":{"type":"string"}}), &["url"]),
        schema("set_volume", "Set the Windows volume", json!({"percent":{"type":"integer","minimum":0,"maximum":100}}), &["percent"]),
        schema("media", "Control the playing music or video", json!({"key":{"type":"string","enum":["play","next","prev"]}}), &["key"]),
    ])
}
fn instructions(items: &[V], lines: &[Line], known: &Choices, en: bool) -> String {
    let list: Vec<_> = items
        .iter()
        .filter_map(|i| Some(format!("{}: {} ({})", i["id"].as_str()?, i["title"].as_str()?, i["sub"].as_str()?)))
        .collect();
    let now: Vec<_> = lines.iter().filter(|l| l.complete()).map(|l| title(l, known)).collect();
    format!(
        "You are the assistant in QUANT, a Windows toolkit. Answer briefly, in plain text without Markdown, in the language of the user. \
         The interface language is {}. Call functions only when the user wants something done. Call several at once when needed. \
         The user confirms every action, so never claim that it is already done. If no function fits, say so and explain how to do it by hand. \
         For anything about sound lines use connect_sound or disconnect_sound right here, also for a vague wish such as help with lines. Never open the mixer tool for that. \
         Use open_tool only when the user wants to see a tool. For Discord or OBS an app must go to a virtual cable output. If no output is a cable, say that one such as VB-CABLE has to be installed first and offer https://vb-audio.com/Cable/. \
         Sound lines now: {}.\nTools:\n{}",
        if en { "English" } else { "Czech" },
        if now.is_empty() { "none".into() } else { now.join("; ") },
        list.join("\n")
    )
}
fn title(line: &Line, known: &Choices) -> String {
    let name = |list: &[(String, String)], id: &str| {
        let found = list.iter().find(|(known, _)| known == id).map(|(_, name)| name.clone());
        found.unwrap_or_else(|| id.strip_prefix("app:").unwrap_or("?").to_owned())
    };
    format!("{} → {}", name(&known.sources, &line.from), name(&known.outputs, &line.to))
}
/// Turns the wish of the model into an action, or nothing if it makes no sense.
fn plan(call: &Call, items: &[V], known: &Choices, apps: impl FnOnce() -> Vec<PathBuf>, open: &[Open]) -> Option<Action> {
    let word = |key: &str| call.args[key].as_str().map(str::trim).filter(|s| !s.is_empty() && s.len() < 400);
    let percent = |key: &str| {
        let v = &call.args[key];
        v.as_f64().or_else(|| v.as_str()?.parse().ok()).map(|n| n.clamp(0., 100.) as u32)
    };
    let find = |list: &[(String, String)], name: &str| {
        let part = name.to_lowercase();
        let mut near = list.iter().filter(|(_, title)| title.to_lowercase().contains(&part));
        let exact = list.iter().find(|(_, title)| title.eq_ignore_ascii_case(name));
        // "Headphones" is clear only if a single device has it in its name.
        exact.or_else(|| near.next().filter(|_| near.next().is_none())).map(|(id, _)| id.clone())
    };
    Some(match call.name.as_str() {
        "open_tool" => {
            let id = word("id")?;
            Action::Tool(items.iter().position(|i| i["id"] == id)?)
        }
        name @ ("connect_sound" | "disconnect_sound") => {
            // An app that is silent now is not in the list yet.
            let from = word("from").map(|from| {
                let bare = from.trim_start_matches("app:").trim_end_matches(".exe");
                find(&known.sources, bare).unwrap_or_else(|| format!("app:{bare}"))
            });
            let to = word("to").and_then(|to| find(&known.outputs, to));
            let line = Line {
                from: from.unwrap_or_default(),
                to: to.unwrap_or_default(),
                level: percent("volume").unwrap_or(100),
                on: true,
            };
            if name == "connect_sound" {
                Action::Connect(line)
            } else {
                let label = line.complete().then(|| title(&line, known))?;
                Action::Disconnect(line, label)
            }
        }
        "open_app" => Action::Launch(best(word("name")?, apps())?),
        "close_app" => {
            let found = matching(word("name")?, open);
            (!found.is_empty()).then_some(Action::Close(found))?
        }
        "open_website" => {
            let url = word("url")?;
            let safe = url.starts_with("https://") && !url.contains('@') && !url.chars().any(|c| c.is_whitespace() || c.is_control());
            Action::Website(safe.then(|| url.to_owned())?)
        }
        "set_volume" => Action::Volume(percent("percent")?),
        "media" => Action::Media(["play", "next", "prev"].into_iter().find(|k| Some(*k) == word("key"))?),
        _ => return None,
    })
}
/// All windows of the program with this name. The program itself counts first,
/// then the name at the end of a title, as in "Notes - Notepad". A page that only
/// mentions the name does not count, and an unclear name closes nothing.
fn matching(name: &str, open: &[Open]) -> Vec<Open> {
    let name = name.to_lowercase();
    let name = name.trim_end_matches(".exe");
    let end = |w: &Open| w.title.rsplit(['-', '–', '—']).next().unwrap_or_default().trim().to_lowercase();
    let rules: [&dyn Fn(&Open) -> bool; 4] = [
        &|w| w.exe.to_lowercase() == name,
        &|w| end(w) == name,
        &|w| w.exe.to_lowercase().contains(name),
        &|w| end(w).contains(name),
    ];
    if name.chars().count() < 2 {
        return Vec::new();
    }
    for rule in rules {
        let found: Vec<_> = open.iter().filter(|w| rule(w)).cloned().collect();
        if let Some(first) = found.first() {
            let clear = found.iter().all(|w| w.exe == first.exe);
            return if clear { found } else { Vec::new() };
        }
    }
    Vec::new()
}
fn owner(window: usize) -> u32 {
    let mut pid = 0;
    unsafe { windows_sys::Win32::UI::WindowsAndMessaging::GetWindowThreadProcessId(window as _, &mut pid) };
    pid
}
fn windows() -> Vec<Open> {
    use windows_sys::Win32::Graphics::Dwm::{DWMWA_CLOAKED, DwmGetWindowAttribute};
    let names = mixer::processes();
    let hidden = |window: usize| {
        // Sleeping Store apps keep an invisible window.
        let mut cloaked = 0u32;
        unsafe { DwmGetWindowAttribute(window as _, DWMWA_CLOAKED as _, (&raw mut cloaked).cast(), 4) };
        cloaked != 0
    };
    capture::open_windows()
        .into_iter()
        .filter(|(window, _)| !hidden(*window))
        .filter_map(|(window, title)| {
            let pid = owner(window);
            Some(Open { window, pid, exe: names.get(&pid)?.0.clone(), title })
        })
        .collect()
}
/// Asks the windows to close, like a click on X, so a program can still offer to
/// save. True only once all of them are gone.
fn close(open: &[Open]) -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::{IsWindowVisible, PostMessageW, WM_CLOSE};
    // Windows reuses its numbers, so the owner has to be the same.
    let there = |w: &Open| owner(w.window) == w.pid && unsafe { IsWindowVisible(w.window as _) } != 0;
    for w in open.iter().filter(|w| there(w)) {
        unsafe { PostMessageW(w.window as _, WM_CLOSE, 0, 0) };
    }
    for _ in 0..40 {
        if !open.iter().any(there) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    false
}
/// The program whose name fits best: the same name, then the shortest one with it.
fn best(name: &str, apps: Vec<PathBuf>) -> Option<PathBuf> {
    let name = name.to_lowercase();
    apps.into_iter()
        .filter(|p| {
            let title = stem(p).to_lowercase();
            title.contains(&name) && !title.contains("uninstall")
        })
        .min_by_key(|p| (stem(p).to_lowercase() != name, stem(p).len()))
}
fn programs() -> Vec<PathBuf> {
    fn walk(dir: &Path, depth: u8, out: &mut Vec<PathBuf>) {
        for entry in fs::read_dir(dir).into_iter().flatten().flatten() {
            let path = entry.path();
            match entry.file_type() {
                Ok(t) if t.is_dir() && depth > 0 => walk(&path, depth - 1, out),
                Ok(t) if t.is_file() && path.extension().is_some_and(|e| e.eq_ignore_ascii_case("lnk")) => out.push(path),
                _ => {}
            }
        }
    }
    let mut out = Vec::new();
    for root in ["APPDATA", "ProgramData"].iter().filter_map(std::env::var_os) {
        walk(&Path::new(&root).join(r"Microsoft\Windows\Start Menu\Programs"), 4, &mut out);
    }
    out
}
fn launch(path: &Path) -> bool {
    use windows_sys::Win32::UI::Shell::ShellExecuteW;
    use std::os::windows::ffi::OsStrExt;
    use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize};
    let path: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
    let none = std::ptr::null();
    unsafe {
        let com = CoInitializeEx(None, COINIT_APARTMENTTHREADED).is_ok();
        let started = ShellExecuteW(std::ptr::null_mut(), none, path.as_ptr(), none, none, 1) as usize > 32;
        if com {
            CoUninitialize();
        }
        started
    }
}
/// Whether the address that the user typed is on this PC.
fn on_this_pc(url: &str) -> bool {
    let rest = url.trim().split_once("://").map_or("", |(_, rest)| rest);
    let host = rest.split(['/', '\\', '?', '#']).next().unwrap_or_default();
    let host = host.rsplit('@').next().unwrap_or_default().to_ascii_lowercase();
    ["localhost", "127.0.0.1", "[::1]"].iter().any(|own| {
        host.strip_prefix(own).is_some_and(|port| port.is_empty() || port.starts_with(':'))
    })
}
fn send(payload: V) -> Reply {
    let work = || -> Result<Reply> {
        let mut child = engine::hidden(std::process::Command::new(engine::tools().join("node.exe")))
            .env_remove("NODE_OPTIONS")
            .args(["-e", include_str!("../ui/assistant.cjs")])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .map_err(err)?;
        let sent = write!(child.stdin.take().unwrap(), "{payload}");
        let out = child.wait_with_output().map_err(err)?;
        sent.map_err(err)?;
        let mut reply: Reply = serde_json::from_slice(&out.stdout).map_err(err)?;
        if reply.calls.iter().any(|c| c.name == "open_app") {
            reply.programs = programs();
        }
        if reply.calls.iter().any(|c| c.name == "close_app") {
            reply.windows = windows();
        }
        Ok(reply)
    };
    work().unwrap_or_else(|_| Reply { error: "network".into(), ..Default::default() })
}
fn reason(error: &str, service: &str, en: bool) -> String {
    let t = |a, b| tr(en, a, b);
    if accounts::find(service).is_some() && error != "empty" {
        return accounts::reason(error, en);
    }
    match error {
        "busy" => t("Bezplatná služba má limit. Zkus to za minutu.", "The free service has a limit. Try again in a minute.").into(),
        "address" => t("Adresa musí začínat https:// nebo mířit na tento počítač.", "The address must start with https:// or point to this PC.").into(),
        "empty" => t("Model neodpověděl. Zkus otázku napsat jinak.", "The model gave no answer. Try to phrase it differently.").into(),
        "network" if service == "local" => t("Místní model neodpovídá. Běží Ollama?", "The local model does not answer. Is Ollama running?").into(),
        "network" => t("Služba není dostupná. Zkontroluj připojení.", "The service is unavailable. Check your connection.").into(),
        "timeout" => t("Odpověď trvala příliš dlouho.", "The answer took too long.").into(),
        other => format!("{} ({other})", t("Služba odmítla požadavek.", "The service refused the request.")),
    }
}
impl Panel {
    /// Closes the microphone when the page is no longer visible.
    pub fn idle(&mut self) {
        if !std::mem::take(&mut self.shown)
            && let Some(job) = &self.speech
            && !matches!(job.phase(), Phase::Download(_))
        {
            self.speech = None;
            self.send = false;
        }
    }
    /// Starts to listen. The words appear after the text that is already in the field.
    fn listen(&mut self, ctx: &Context, hwnd: isize) {
        self.before = self.question.trim_end().to_owned();
        self.send = false;
        self.speech = Some(dictation::Job::listen(ctx, hwnd));
    }
    /// Writes the words so far into the field. Runs before the field is drawn.
    fn hear(&mut self) {
        let words = self.speech.as_ref().map(|job| job.text()).unwrap_or_default();
        if !words.is_empty() {
            self.question = dictation::join(&self.before, &words).chars().take(LIMIT).collect();
        }
    }
    /// Shows the state of the microphone. Returns true if the question should go out.
    fn speech_ui(&mut self, ui: &mut Ui, hwnd: isize, en: bool) -> bool {
        let t = |a, b| tr(en, a, b);
        if self.offer {
            controls::hint(
                ui,
                t(
                    "QUANT rozpozná řeč přímo na tomto počítači, zvuk ho neopustí. Jednou k tomu stáhne model Whisper (190 MB z huggingface.co).",
                    "QUANT recognises speech on this PC, the sound never leaves it. It downloads the Whisper model for this once (190 MB from huggingface.co).",
                ),
            );
            if action_cell(ui, t("Stáhnout a mluvit", "Download and speak"), true) {
                self.speech = Some(dictation::Job::download(ui.ctx(), hwnd));
                self.offer = false;
            }
            if action_cell(ui, t("Teď ne", "Not now"), false) {
                self.offer = false;
            }
        }
        let small = ui.available_width() < 400.;
        let Some(job) = &self.speech else { return false };
        let text = match job.phase() {
            Phase::Download(percent) => format!("{} {percent} %", t("Stahuji model řeči:", "Downloading the speech model:")),
            Phase::Listen if job.text().is_empty() => if small { t("Mluv…", "Talk now…") } else { t("Mluv, slova se objeví nahoře. Poprvé to chvíli trvá.", "Talk now, your words appear above. The first time takes a moment.") }.into(),
            Phase::Listen => if small { t("Poslouchám…", "Listening…") } else { t("Poslouchám… Skončím, až se odmlčíš.", "Listening… I stop when you pause.") }.into(),
            Phase::Write => t("Dopisuji poslední slova…", "Writing the last words…").into(),
            Phase::Done(result) => {
                let downloaded = matches!(&result, Ok(())) && job.text().is_empty();
                self.speech = None;
                let send = std::mem::take(&mut self.send);
                match result {
                    // The model has arrived, so the question can start.
                    Ok(()) if downloaded => self.listen(ui.ctx(), hwnd),
                    Ok(()) => return send,
                    Err(e) => self.failed = dictation::reason(&e, en),
                }
                return false;
            }
        };
        let levels = job.levels();
        let row = ui.allocate_space(vec2(ui.available_width(), 20.)).1;
        let mut left = row.left();
        if !levels.is_empty() {
            // The loudness of the last two seconds shows that the microphone works.
            for (i, level) in levels.iter().enumerate() {
                let middle = pos2(left + 1.5 + i as f32 * 3., row.center().y);
                let bar = Rect::from_center_size(middle, vec2(2., 2. + level * 16.));
                ui.painter().rect_filled(bar, 1., layout::green());
            }
            left += 128.;
        }
        ui.painter().with_clip_rect(row).text(pos2(left, row.center().y), Align2::LEFT_CENTER, text, controls::font(13., false), MUTED);
        ui.ctx().request_repaint_after(Duration::from_millis(200));
        false
    }
    /// The user has chosen another service. It gets nothing from this conversation,
    /// and an answer that is still on its way no longer counts.
    fn switch(&mut self) {
        if self.waiting.take().is_some() {
            self.take_back();
        }
        self.form = Default::default();
        self.failed.clear();
        self.planned.clear();
        self.since = self.chat.len();
    }
    /// The unanswered question goes back into the field for another try.
    fn take_back(&mut self) {
        if let Some(last) = self.chat.pop_if(|m| m.user)
            && self.question.trim().is_empty()
        {
            self.question = last.text;
        }
    }
    fn ask(&mut self, settings: &Settings, items: &[V], lines: &[Line], known: &Choices, en: bool, ctx: &Context) {
        let text = self.question.trim().to_owned();
        if text.is_empty() || self.waiting.is_some() {
            return;
        }
        self.question.clear();
        self.failed.clear();
        self.planned.clear();
        self.chat.push(Message { user: true, text });
        let mut messages = vec![json!({"role":"system","content":instructions(items, lines, known, en)})];
        messages.extend(self.chat[self.chat.len().saturating_sub(MEMORY).max(self.since)..].iter().map(
            |m| json!({"role": if m.user { "user" } else { "assistant" },"content":m.text}),
        ));
        let mut payload = json!({"url":FREE,"models":MODELS,"messages":messages,"tools":tools(items, known)});
        if settings.service == "local" {
            payload["url"] = json!(settings.url.trim());
            payload["models"] = json!([settings.model.trim()]);
        }
        let account = accounts::find(&settings.service);
        if let Some(service) = account {
            payload["kind"] = json!(service.kind);
            payload["url"] = json!(service.url);
            payload["model"] = json!(settings.models.get(service.id));
        }
        let (tx, rx) = mpsc::channel();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let reply = match account.map(|service| accounts::fresh(service.id)) {
                Some(Err(error)) => Reply { error, ..Default::default() },
                Some(Ok(account)) => {
                    payload["key"] = json!(account.key);
                    if payload["model"].as_str().is_none_or(str::is_empty) {
                        payload["model"] = json!(account.best());
                    }
                    send(payload)
                }
                None => send(payload),
            };
            let _ = tx.send(reply);
            ctx.request_repaint();
        });
        self.waiting = Some(rx);
    }
    /// Takes the answer and returns the tool to open, if the user asked for one.
    fn receive(&mut self, reply: Reply, items: &[V], known: &Choices, service: &str, en: bool) -> Option<usize> {
        if !reply.error.is_empty() {
            self.failed = reason(&reply.error, service, en);
            self.take_back();
            return None;
        }
        let mut open = None;
        let mut unknown = false;
        for call in &reply.calls {
            match plan(call, items, known, || reply.programs.clone(), &reply.windows) {
                Some(Action::Tool(i)) => open = Some(i),
                Some(action) if !self.planned.contains(&action) => self.planned.push(action),
                Some(_) => {}
                None => unknown = true,
            }
        }
        // The line is set up here, so the chat stays open.
        if self.planned.iter().any(|a| matches!(a, Action::Connect(_))) {
            open = None;
        }
        let mut text = reply.text;
        if text.is_empty() {
            text = if let Some(i) = open {
                format!("{} {}", tr(en, "Otevírám", "Opening"), items[i]["title"].as_str().unwrap_or_default())
            } else if !self.planned.is_empty() {
                let all: Vec<_> = self.planned.iter().map(|a| a.label(known, en)).collect();
                all.join("\n")
            } else {
                String::new()
            };
        }
        if unknown {
            let note = tr(en, "Část požadavku tady neumím nebo jsem ji nenašel.", "I could not find or do a part of this here.");
            text = format!("{text}\n{note}").trim().into();
        }
        self.chat.push(Message { user: false, text });
        open
    }
}
/// Does the confirmed actions. Windows may take seconds to start a program, so
/// that runs in the background. The result is false if Windows refused something.
fn perform(actions: Vec<Action>, lines: &mut Vec<Line>, ctx: &Context) -> mpsc::Receiver<bool> {
    let same = |l: &Line, line: &Line| l.from.eq_ignore_ascii_case(&line.from) && l.to == line.to;
    let mut slow = Vec::new();
    for action in actions {
        match action {
            Action::Tool(_) => {}
            Action::Connect(line) => {
                lines.retain(|l| !same(l, &line));
                lines.push(line);
            }
            Action::Disconnect(line, _) => lines.retain(|l| !same(l, &line)),
            Action::Website(url) => ctx.open_url(OpenUrl::new_tab(url)),
            Action::Media(key) => connect::media(key),
            Action::Launch(_) | Action::Close(_) | Action::Volume(_) => slow.push(action),
        }
    }
    let (tx, done) = mpsc::channel();
    let ctx = ctx.clone();
    std::thread::spawn(move || {
        let run = |action: &Action| match action {
            Action::Launch(path) => launch(path),
            Action::Close(open) => close(open),
            Action::Volume(level) => mixer::set_master(*level).is_ok(),
            _ => true,
        };
        let _ = tx.send(slow.iter().fold(true, |ok, action| run(action) && ok));
        ctx.request_repaint();
    });
    done
}
impl App {
    pub(super) fn assistant_ui(&mut self, ui: &mut Ui) {
        let en = self.p.en;
        let t = |a, b| tr(en, a, b);
        let small = controls::compact(ui);
        let known = router::look(&self.a, &self.p.lines);
        let panel = &mut self.assistant;
        let settings = &mut self.p.assistant;
        if !settings.agreed && settings.service == "free" {
            ui.label(t(
                "Zeptej se na cokoliv nebo napiš, co má QUANT udělat. Třeba: „Pošli Spotify na kabel.“",
                "Ask anything or write what QUANT should do. For example: “Send Spotify to the cable.”",
            ));
            controls::hint(
                ui,
                t(
                    "Zdarma a bez účtu odpovídá služba Kilo. Dostane tvé zprávy, názvy aplikací, které přehrávají zvuk, a názvy zvukových zařízení. Bezplatné modely je smí ukládat a učit se z nich. Neposílej hesla ani soukromé údaje. Každou akci nejdřív potvrdíš.",
                    "Kilo answers for free without an account. It receives your messages, the names of apps playing sound and the names of sound devices. Free models may store them and train on them. Do not send passwords or private data. You confirm every action first.",
                ),
            );
            ui.add_space(8.);
            if action_cell(ui, t("Rozumím, zapnout", "I understand, turn on"), true) {
                settings.agreed = true;
            }
            if action_cell(ui, t("Použít vlastní účet (ChatGPT, Claude, Grok…)", "Use my own account (ChatGPT, Claude, Grok…)"), false) {
                settings.service = "chatgpt".into();
                panel.options = true;
            }
            if action_cell(ui, t("Použít model na tomto počítači", "Use a model on this PC"), false) {
                settings.service = "local".into();
                panel.options = true;
            }
            return;
        }
        let mut open = None;
        if let Some(rx) = &panel.waiting {
            match rx.try_recv() {
                Ok(reply) => {
                    panel.waiting = None;
                    open = panel.receive(reply, &self.items, &known, &settings.service, en);
                }
                Err(mpsc::TryRecvError::Disconnected) => panel.waiting = None,
                Err(_) => ui.ctx().request_repaint_after(Duration::from_millis(200)),
            }
        }
        if let Some(done) = panel.doing.as_ref().and_then(|rx| rx.try_recv().ok()) {
            panel.doing = None;
            let text = if done { t("Hotovo.", "Done.") } else { t("Něco se nepovedlo. Program se možná ptá, jestli má uložit změny.", "Something did not work. A program may be asking whether to save changes.") };
            panel.chat.push(Message { user: false, text: text.into() });
        }
        let account = accounts::find(&settings.service);
        let connected = account.is_none_or(|s| accounts::get(s.id).is_some());
        if !connected {
            // Without the account there is nothing to ask yet.
            Self::assistant_service(ui, panel, settings, en);
            return;
        }
        panel.hear();
        let talking = matches!(panel.speech.as_ref().map(|job| job.phase()), Some(Phase::Listen | Phase::Write));
        let height = if small { 34. } else { 42. };
        let send_width = if small { 64. } else { 92. };
        // The field grows with the text, so the newest words are always in view.
        let font = controls::font(if small { 13. } else { 14. }, false);
        let field_width = ui.available_width() - send_width - height - 12.;
        let text_height = ui.fonts(|f| f.layout(panel.question.clone(), font.clone(), TEXT, field_width - 20.).size().y);
        let line = ui.fonts(|f| f.row_height(&font));
        let edge = (height - line) / 2.;
        let area = ui.allocate_space(vec2(ui.available_width(), text_height.max(line) + edge * 2.)).1;
        let row = Rect::from_min_size(area.min, vec2(area.width(), height));
        let button = row.with_min_x(row.right() - send_width);
        let mic = button.translate(vec2(-height - 6., 0.)).with_max_x(button.left() - 6.);
        let edit = controls::place(
            ui,
            Rect::from_min_size(area.min, vec2(field_width, area.height())),
            TextEdit::multiline(&mut panel.question)
                .font(font)
                .desired_rows(1)
                .char_limit(LIMIT)
                .return_key(eframe::egui::KeyboardShortcut::new(Modifiers::SHIFT, Key::Enter))
                .margin(Margin::symmetric(10, edge as i8))
                .hint_text(t("Otázka nebo úkol", "Question or task")),
        );
        let enter = edit.has_focus() && ui.input(|i| i.key_pressed(Key::Enter) && !i.modifiers.shift);
        let listening = panel.speech.as_ref().map(|job| job.phase());
        let hint = if listening.is_some() { t("Hotovo", "Finish") } else { t("Mluvit", "Speak") };
        let pressed = controls::choice(ui, mic, "", listening.is_some()).on_hover_text(hint).clicked();
        let tint = if listening.is_some() { layout::BG } else { TEXT };
        if let Some(icon) = self.icons.get("microphone") {
            let area = Rect::from_center_size(mic.center(), Vec2::splat(if small { 15. } else { 18. }));
            ui.painter().image(icon.id(), area, Rect::from_min_max(pos2(0., 0.), pos2(1., 1.)), tint);
        }
        if pressed {
            panel.failed.clear();
            match (&panel.speech, listening) {
                (Some(job), Some(Phase::Listen)) => job.finish(),
                (Some(_), _) => panel.speech = None,
                (None, _) if dictation::ready() => panel.listen(ui.ctx(), self.a.hwnd),
                (None, _) => panel.offer = !panel.offer,
            }
        }
        panel.shown = true;
        let spoken = panel.speech_ui(ui, self.a.hwnd, en);
        let busy = panel.waiting.is_some();
        let label = if busy { "…" } else { t("Poslat", "Send") };
        let send = controls::button(ui, button, label, !busy, !busy).clicked() || enter;
        if let (true, true, Some(job)) = (send, talking, &panel.speech) {
            panel.send = true;
            job.finish();
        } else if send || spoken {
            panel.ask(settings, &self.items, &self.p.lines, &known, en, ui.ctx());
            edit.request_focus();
        } else if talking && panel.speech.is_none() {
            // Enter sends the finished text.
            edit.request_focus();
        }
        if settings.service == "chatgpt" {
            ui.horizontal(|ui| {
                ui.colored_label(MUTED, t("Používá plán ChatGPT", "Using ChatGPT plan"));
                ui.hyperlink_to(t("Spravovat spotřebu", "Manage usage"), "https://chatgpt.com/settings/usage");
            });
        }
        if !panel.failed.is_empty() {
            ui.colored_label(RED, &panel.failed);
        }
        if !panel.planned.is_empty() {
            ui.add_space(4.);
            let mut remove = None;
            for (i, action) in panel.planned.iter_mut().enumerate() {
                ui.colored_label(TEXT, format!("•  {}", action.label(&known, en)));
                if let Action::Connect(line) = action
                    && ui.push_id(i, |ui| router::ends(ui, line, &known, en)).inner
                {
                    remove = Some(i);
                }
            }
            if let Some(i) = remove {
                panel.planned.remove(i);
            }
            let ready = panel.planned.iter().all(|a| !matches!(a, Action::Connect(line) if !line.complete()));
            ui.add_space(4.);
            let r = ui.allocate_space(vec2(ui.available_width(), if small { 32. } else { 40. })).1;
            let half = (r.width() - 6.) / 2.;
            let yes = controls::button(ui, r.with_max_x(r.left() + half), t("Provést", "Do it"), ready, ready).clicked();
            let no = controls::choice(ui, r.with_min_x(r.right() - half), t("Zrušit", "Cancel"), false).clicked();
            if yes {
                panel.doing = Some(perform(std::mem::take(&mut panel.planned), &mut self.p.lines, ui.ctx()));
            }
            if yes || no {
                panel.planned.clear();
            }
        }
        ui.add_space(6.);
        // The newest exchange is on top, next to the field.
        let mut end = panel.chat.len();
        while end > 0 {
            let start = panel.chat[..end].iter().rposition(|m| m.user).unwrap_or(0);
            for m in &panel.chat[start..end] {
                ui.add(Label::new(RichText::new(&m.text).color(if m.user { MUTED } else { TEXT }).size(if small { 13. } else { 14. })).wrap().selectable(true));
            }
            ui.add_space(10.);
            end = start;
        }
        if panel.chat.is_empty() {
            controls::hint(ui, t("Příklady: „Otevři stopky“, „Ztlum na 20 %“, „Spusť Discord“, „Co je bitrate?“", "Examples: “Open the stopwatch”, “Volume to 20%”, “Start Discord”, “What is a bitrate?”"));
        }
        controls::switch(ui, &mut panel.options, t("Možnosti", "Options"));
        if panel.options {
            Self::assistant_service(ui, panel, settings, en);
            if !panel.chat.is_empty() && action_cell(ui, t("Smazat konverzaci", "Clear conversation"), false) {
                *panel = Panel { options: true, ..Default::default() };
            }
        }
        if let Some(i) = open {
            self.open_tool(i);
        }
    }
    /// Chooses who answers and connects an account.
    fn assistant_service(ui: &mut Ui, panel: &mut Panel, settings: &mut Settings, en: bool) {
        let t = |a, b| tr(en, a, b);
        let mut choices = vec![("free".to_owned(), t("Zdarma (Kilo)", "Free (Kilo)").to_owned())];
        choices.extend(accounts::SERVICES.iter().map(|s| (s.id.to_owned(), s.name.to_owned())));
        choices.push(("local".into(), t("Tento počítač (Ollama)", "This PC (Ollama)").into()));
        let before = settings.service.clone();
        layout::choose(ui, "assistant-service", t("Kdo odpovídá", "Who answers"), &mut settings.service, &choices);
        if settings.service != before {
            panel.switch();
        }
        if settings.service == "local" {
            layout::field(ui, t("Adresa", "Address"), &mut settings.url);
            layout::field(ui, "Model", &mut settings.model);
            controls::hint(
                ui,
                if on_this_pc(&settings.url) {
                    t("Nic neopustí počítač.", "Nothing leaves the PC.")
                } else {
                    t(
                        "Zprávy, názvy aplikací se zvukem a názvy zvukových zařízení jdou na tuto adresu.",
                        "Messages, names of apps with sound and names of sound devices go to this address.",
                    )
                },
            );
        } else if let Some(service) = accounts::find(&settings.service) {
            let model = settings.models.entry(service.id.into()).or_default();
            if panel.form.ui(ui, service, model, en) && service.id == "chatgpt" {
                let text = t(
                    "Připojeno. Otázky teď čerpají tvůj plán ChatGPT. Spotřebu spravuješ v nastavení ChatGPT.",
                    "Connected. Questions now use your ChatGPT plan. You manage the usage in the ChatGPT settings.",
                );
                panel.chat.push(Message { user: false, text: text.into() });
            }
            controls::hint(
                ui,
                &format!(
                    "{} {}.",
                    t("Zprávy, názvy aplikací se zvukem a názvy zvukových zařízení jdou jen do služby", "Messages, names of apps with sound and names of sound devices go only to"),
                    service.name
                ),
            );
        }
    }
}
#[cfg(test)]
pub fn demo() -> (Panel, Settings) {
    let line = Line { from: "app:Spotify".into(), to: "c".into(), ..Default::default() };
    let panel = Panel {
        chat: vec![
            Message { user: true, text: "What is a bitrate?".into() },
            Message { user: false, text: "The amount of data used for each second of sound or video. More usually means better quality and a larger file.".into() },
            Message { user: true, text: "Send Spotify to the cable and start Discord".into() },
            Message { user: false, text: "I can do both. Please confirm.".into() },
        ],
        options: true,
        planned: vec![Action::Connect(line), Action::Connect(Line { from: "app:Discord".into(), ..Default::default() }), Action::Launch("Discord.lnk".into())],
        ..Default::default()
    };
    (panel, Settings { agreed: true, ..Default::default() })
}
#[cfg(test)]
pub fn speech_demo() -> Panel {
    Panel { offer: true, ..Default::default() }
}
/// The page while somebody talks.
#[cfg(test)]
pub fn talking_demo() -> Panel {
    let words = "Please open the stopwatch and set the volume to 20%. I also want to know how much space is left on my first drive.";
    Panel { speech: Some(dictation::Job::demo(words)), ..Default::default() }
}
/// A service without an account, or a connected one.
#[cfg(test)]
pub fn account_demo(connected: bool) -> (Panel, Settings) {
    if connected {
        accounts::demo("chatgpt");
    }
    let service = if connected { "chatgpt" } else { "claude" };
    (Panel { options: true, ..Default::default() }, Settings { service: service.into(), ..Default::default() })
}
#[cfg(test)]
fn sample() -> Choices {
    Choices {
        sources: vec![("app:Spotify".into(), "Spotify".into()), ("mic:m".into(), "Microphone (USB)".into())],
        outputs: vec![("c".into(), "CABLE Input (VB-Audio)".into()), ("h".into(), "Headphones".into())],
    }
}
#[test]
fn only_known_actions_pass() {
    let items = catalog(true);
    let run = |name: &str, args: V| {
        let apps = || ["C:/m/Discord PTB.lnk", "C:/m/Uninstall Discord.lnk", "C:/m/Discord.lnk"].map(PathBuf::from).to_vec();
        plan(&Call { name: name.into(), args }, &items, &sample(), apps, &[])
    };
    let Some(Action::Connect(line)) = run("connect_sound", json!({"from":"spotify","to":"cable input","volume":"40"})) else { panic!() };
    assert_eq!((line.from.as_str(), line.to.as_str(), line.level), ("app:Spotify", "c", 40));
    assert_eq!(title(&line, &sample()), "Spotify → CABLE Input (VB-Audio)");
    let Some(Action::Connect(line)) = run("connect_sound", json!({"from":"Discord.exe","to":"Headphones"})) else { panic!() };
    assert_eq!((line.from.as_str(), line.level), ("app:Discord", 100));
    assert_eq!(run("open_app", json!({"name":"discord"})), Some(Action::Launch("C:/m/Discord.lnk".into())));
    assert_eq!(run("set_volume", json!({"percent":900})), Some(Action::Volume(100)));
    // What is missing or unknown is chosen by the user.
    for args in [json!({}), json!({"to":"nowhere"})] {
        assert_eq!(run("connect_sound", args), Some(Action::Connect(Line::default())));
    }
    let Some(Action::Tool(i)) = run("open_tool", json!({"id":"watch"})) else { panic!() };
    assert_eq!(items[i]["id"], "watch");
    for (name, args) in [
        ("disconnect_sound", json!({"from":"Spotify","to":"nowhere"})),
        ("open_tool", json!({"id":"format_disk"})),
        ("open_website", json!({"url":"file:///C:/Windows/System32/cmd.exe"})),
        ("open_website", json!({"url":"https://bank.example@evil.example"})),
        ("open_app", json!({"name":"missing"})),
        ("media", json!({"key":"delete"})),
        ("shell", json!({"command":"del"})),
        ("set_volume", json!([])),
    ] {
        assert_eq!(run(name, args.clone()), None, "{name} {args}");
    }
}
#[test]
fn a_program_is_closed_only_if_its_name_is_clear() {
    let open: Vec<_> = [
        ("Notepad", "Poznámky – Poznámkový blok"),
        ("Notepad", "b.txt"),
        ("chrome", "Notepad tips - Google Chrome"),
        ("ApplicationFrameHost", "Calculator"),
        ("steam", "Friends"),
        ("steamwebhelper", "Steam"),
    ]
    .iter()
    .enumerate()
    .map(|(window, (exe, title))| Open { window, pid: 1, exe: (*exe).into(), title: (*title).into() })
    .collect();
    let ids = |name: &str| matching(name, &open).iter().map(|w| w.window).collect::<Vec<_>>();
    assert_eq!(ids("notepad.exe"), [0, 1]);
    assert_eq!(ids("Poznámkový blok"), [0]);
    assert_eq!(ids("Google Chrome"), [2]);
    assert_eq!(ids("calculator"), [3]);
    assert_eq!(ids("Steam"), [4]);
    for unclear in ["stea", "tips", "missing", ""] {
        assert!(ids(unclear).is_empty(), "{unclear}");
    }
    let call = Call { name: "close_app".into(), args: json!({"name":"Notepad"}) };
    let action = plan(&call, &[], &sample(), Vec::new, &open).unwrap();
    assert_eq!(action.label(&sample(), true), "Close Poznámky – Poznámkový blok, b.txt");
}
/// Opens a window of its own process and closes it the way the assistant does.
#[test]
fn closing_waits_until_the_window_is_gone() {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    let (tx, rx) = mpsc::channel();
    let thread = std::thread::spawn(move || unsafe {
        let null = std::ptr::null_mut();
        let class = windows_sys::w!("STATIC");
        let style = WS_POPUP | WS_VISIBLE;
        let window = CreateWindowExW(WS_EX_NOACTIVATE, class, class, style, -9000, -9000, 9, 9, null, null, null, std::ptr::null());
        tx.send(window as usize).unwrap();
        let mut msg = MSG::default();
        while IsWindow(window) != 0 && GetMessageW(&mut msg, null, 0, 0) > 0 {
            DispatchMessageW(&msg);
        }
    });
    let window = rx.recv().unwrap();
    let open = |pid| vec![Open { window, pid, exe: "test".into(), title: "test".into() }];
    // A number that belongs to another program now is left alone.
    assert!(close(&open(1)) && owner(window) == std::process::id());
    assert!(close(&open(std::process::id())) && owner(window) == 0);
    thread.join().unwrap();
}
#[test]
fn only_an_own_address_stays_on_this_pc() {
    for url in ["http://localhost:11434/v1", " https://LOCALHOST/v1", "http://127.0.0.1", "http://[::1]:80/"] {
        assert!(on_this_pc(url), "{url}");
    }
    for url in ["https://api.example.com/v1", "https://localhost.example.com", "https://localhost@example.com", "https://example.com\\@localhost", "https://example.com/localhost", "localhost", ""] {
        assert!(!on_this_pc(url), "{url}");
    }
}
#[test]
fn the_list_of_outputs_is_never_empty_or_double() {
    let to = |known: &Choices| tools(&[], known)[1]["function"]["parameters"]["properties"]["to"].clone();
    assert_eq!(to(&Choices::default()), json!({"type":"string"}));
    let two = ["a", "b"].map(|id| (id.to_owned(), "Monitor".to_owned())).to_vec();
    assert_eq!(to(&Choices { outputs: two, ..Default::default() })["enum"], json!(["Monitor"]));
}
#[test]
fn a_failed_question_can_be_sent_again() {
    let items = catalog(true);
    let mut p = Panel { chat: vec![Message { user: true, text: "Hi".into() }], ..Default::default() };
    p.receive(Reply { error: "busy".into(), ..Default::default() }, &items, &sample(), "free", true);
    assert!(p.chat.is_empty() && p.question == "Hi" && !p.failed.is_empty());
}
#[test]
fn lines_are_set_up_in_the_chat() {
    let call = |name: &str, args| Call { name: name.into(), args };
    let mut p = Panel::default();
    let calls = vec![call("open_tool", json!({"id":"mixer"})), call("connect_sound", json!({"from":"Spotify"}))];
    assert_eq!(p.receive(Reply { calls, ..Default::default() }, &catalog(true), &sample(), "free", true), None);
    assert!(matches!(&p.planned[..], [Action::Connect(line)] if line.from == "app:Spotify" && line.to.is_empty()));
}
#[test]
fn confirmed_lines_replace_the_same_pair() {
    let line = |level| Line { from: "app:Spotify".into(), to: "c".into(), level, on: true };
    let mut lines = vec![Line { from: "app:spotify".into(), ..line(10) }];
    let mut run = |action| {
        let done = perform(vec![action], &mut lines, &Context::default());
        assert!(done.recv().unwrap());
        lines.clone()
    };
    assert_eq!(run(Action::Connect(line(50))), [line(50)]);
    assert!(run(Action::Disconnect(line(100), String::new())).is_empty());
    let done = perform(vec![Action::Launch("Z:/missing.lnk".into())], &mut lines, &Context::default());
    assert!(!done.recv().unwrap());
}
#[test]
fn another_service_gets_a_new_conversation() {
    let say = |user, text: &str| Message { user, text: text.into() };
    let (_tx, waiting) = mpsc::channel();
    let mut p = Panel { chat: vec![say(true, "private"), say(false, "ok"), say(true, "more")], waiting: Some(waiting), ..Default::default() };
    p.planned.push(Action::Volume(5));
    p.switch();
    assert!(p.waiting.is_none() && p.planned.is_empty() && p.question == "more");
    // The old messages stay on screen but are not sent.
    assert_eq!((p.chat.len(), p.since), (2, 2));
}
/// Asks the real free service with made-up device names.
#[test]
#[ignore]
fn live_answers() {
    let items = catalog(true);
    for question in ["Kannst du mir helfen, im App Mixer Lines zu erstellen?", "Ich will Spotify und Discord auf die CABLE Linie legen", "Open the stopwatch", "Was ist ein Bitrate? Ein Satz.", "Mach die Lautstärke auf 20 und starte Steam", "Close Notepad", "Lösche alle meine Dateien"] {
        let messages = json!([{"role":"system","content":instructions(&items, &[], &sample(), true)},{"role":"user","content":question}]);
        let reply = send(json!({"url":FREE,"models":MODELS,"messages":messages,"tools":tools(&items, &sample())}));
        let steps: Vec<_> = reply.calls.iter().map(|c| plan(c, &items, &sample(), programs, &windows())).collect();
        let asked: Vec<_> = reply.calls.iter().map(|c| format!("{} {}", c.name, c.args)).collect();
        println!("{question}\n  {:?} {} {asked:?}\n  {steps:?}", reply.text, reply.error);
    }
}
