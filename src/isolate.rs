//! Isolate: starts an installed program in its own profile, for example a second
//! Discord with another account. A profile has its own logins, settings and cache,
//! the files of the user stay the same. The page is here, the work is in `isolate/`.
use super::{
    controls,
    layout::{self, MUTED, RED, TEXT, green, tr},
};
use eframe::egui::*;
use std::{
    collections::{HashMap, HashSet},
    ffi::OsString,
    path::PathBuf,
    sync::mpsc::{Receiver, Sender, channel},
    time::{Duration, Instant},
};

mod apps;
mod junction;
mod launch;
mod profile;
mod shortcut;
mod win;
use apps::App;
use launch::{Request, Started, Target};

type Result<T> = std::result::Result<T, String>;
/// First argument when QUANT only starts a program: from a shortcut on the
/// desktop, or as the copy with administrator rights.
pub const ARGUMENT: &str = "--isolate";
const ROW: f32 = 38.;
/// Pixels of an icon, sharp also on large screens.
const ICON: i32 = 48;
/// The same start again this soon is a double click, not a wish for two copies.
const AGAIN: Duration = Duration::from_secs(1);

/// What a shortcut or the first QUANT asks for.
#[derive(Debug, PartialEq)]
struct Order {
    target: Target,
    profile: Option<String>,
    admin: bool,
    home: Option<PathBuf>,
}
/// Reads the arguments that `launch::command_line` writes.
fn order(args: &[OsString]) -> Result<Order> {
    let mut args = args.iter().map(|a| a.to_str().ok_or("Not a valid text"));
    let mut next = || args.next().ok_or("An argument is missing")?;
    if next()? != "run" {
        return Err("Unknown command".into());
    }
    let (mut admin, mut cwd, mut text, mut home) = (false, None, String::new(), None);
    let name = loop {
        match next()? {
            "--admin" => admin = true,
            "--cwd" => cwd = Some(PathBuf::from(next()?)),
            "--args" => text = next()?.into(),
            "--home" => home = Some(PathBuf::from(next()?)).filter(|p| p.is_absolute()),
            // A profile name may look like an option.
            "--" => break next()?,
            other if other.starts_with("--") => return Err(format!("Unknown option {other}")),
            name => break name,
        }
    };
    let profile = (name != "none").then(|| name.to_owned());
    if let Some(name) = &profile {
        profile::dir(&PathBuf::new(), name)?;
    }
    let exe = PathBuf::from(next()?);
    if !exe.is_absolute() {
        return Err("The program needs its full path".into());
    }
    Ok(Order { target: Target { exe, args: text, cwd }, profile, admin, home })
}
/// Starts what the command line asks for, without a window. Returns the exit code.
pub fn command() -> i32 {
    let args: Vec<OsString> = std::env::args_os().skip(2).collect();
    let started = order(&args).and_then(|order| {
        if let Some(home) = &order.home {
            // SAFETY: this process has no other threads yet.
            unsafe { std::env::set_var("ISOLATE_HOME", home) };
        }
        launch::launch(&Request { target: &order.target, profile: order.profile.as_deref(), admin: order.admin })
    });
    match started {
        Ok(_) => 0,
        Err(e) => {
            win::show_error("QUANT · Isolate", &e);
            1
        }
    }
}

enum News {
    Apps(Result<Vec<App>>),
    Icon(String, usize, usize, Vec<u8>),
    /// A program was started, a shortcut was made or a profile was deleted.
    Done(Result<String>),
}
#[derive(Default)]
pub struct Panel {
    link: Option<(Sender<News>, Receiver<News>)>,
    /// Asks for the icon of a program. Only the visible ones are loaded.
    ask: Option<Sender<String>>,
    asked: HashSet<String>,
    icons: HashMap<String, TextureHandle>,
    apps: Vec<App>,
    loading: bool,
    query: String,
    selected: Option<String>,
    profiles: Vec<String>,
    /// Empty: the normal data of the user.
    profile: String,
    /// The name of a new profile while it is typed.
    name: Option<String>,
    delete: bool,
    admin: bool,
    busy: bool,
    last: Option<(String, Instant)>,
    message: String,
    failed: bool,
}
impl Panel {
    /// Finds the programs and prepares the loading of icons.
    fn open(&mut self, ctx: &Context) {
        let (tx, rx) = channel();
        let (ask, wanted) = channel::<String>();
        let (news, repaint) = (tx.clone(), ctx.clone());
        std::thread::spawn(move || {
            let _ = news.send(News::Apps(apps::discover()));
            repaint.request_repaint();
        });
        let (news, repaint) = (tx.clone(), ctx.clone());
        std::thread::spawn(move || {
            win::com_init();
            for source in wanted {
                if let Some((w, h, pixels)) = win::icon_rgba(&source, ICON) {
                    if news.send(News::Icon(source, w, h, pixels)).is_err() {
                        return;
                    }
                    repaint.request_repaint();
                }
            }
        });
        (self.link, self.ask, self.loading) = (Some((tx, rx)), Some(ask), true);
        self.refresh();
    }
    fn refresh(&mut self) {
        self.profiles = profile::list(&profile::root());
        if !self.profile.is_empty() && !self.profiles.contains(&self.profile) {
            self.profile.clear();
        }
    }
    fn say(&mut self, result: Result<String>) {
        self.failed = result.is_err();
        self.message = result.unwrap_or_else(|e| e);
    }
    fn receive(&mut self, ctx: &Context) {
        while let Some(Ok(news)) = self.link.as_ref().map(|(_, rx)| rx.try_recv()) {
            match news {
                News::Apps(Ok(apps)) => {
                    self.loading = false;
                    // Programs that were added during the search stay on top.
                    self.apps.extend(apps);
                }
                News::Apps(Err(e)) => {
                    self.loading = false;
                    self.say(Err(e));
                }
                News::Icon(source, w, h, pixels) => {
                    let image = ColorImage::from_rgba_premultiplied([w, h], &pixels);
                    self.icons.insert(source.clone(), ctx.load_texture(source, image, TextureOptions::LINEAR));
                }
                News::Done(result) => {
                    self.busy = false;
                    self.say(result);
                    self.refresh();
                }
            }
        }
    }
    /// Runs something that may wait, for example for the question of Windows.
    fn later(&mut self, ctx: &Context, work: impl FnOnce() -> Result<String> + Send + 'static) {
        let Some((tx, _)) = &self.link else { return };
        let (tx, ctx) = (tx.clone(), ctx.clone());
        (self.busy, self.delete) = (true, false);
        self.message.clear();
        std::thread::spawn(move || {
            win::com_init();
            let _ = tx.send(News::Done(work()));
            ctx.request_repaint();
        });
    }
    fn add(&mut self, path: PathBuf) {
        // The shell reads shortcuts and wants its own thread.
        let app = std::thread::spawn(move || App::from_path(&path)).join().unwrap_or(Err("Error".into()));
        match app {
            Ok(app) => {
                self.query.clear();
                self.selected = Some(app.icon_source.clone());
                self.apps.retain(|a| !a.icon_source.eq_ignore_ascii_case(&app.icon_source));
                self.apps.insert(0, app);
                self.message.clear();
            }
            Err(e) => self.say(Err(e)),
        }
    }
    /// Programs that fit the search. Names that start with it come first.
    fn found(&self) -> Vec<usize> {
        let q = self.query.trim().to_lowercase();
        let mut out: Vec<usize> = (0..self.apps.len())
            .filter(|&i| q.is_empty() || self.apps[i].name.to_lowercase().contains(&q))
            .collect();
        out.sort_by_key(|&i| !self.apps[i].name.to_lowercase().starts_with(&q));
        out
    }
    /// The chosen program with everything a start needs.
    fn choice(&self, en: bool) -> Result<(App, Target, Option<String>)> {
        let t = |a: &'static str, b: &'static str| tr(en, a, b);
        let app = self.selected.as_ref().and_then(|s| self.apps.iter().find(|a| a.icon_source == *s));
        let app = app.ok_or_else(|| t("Nejdřív vyber program.", "Choose a program first."))?;
        let own = !self.profile.is_empty();
        // Without this it would open with the normal login although a profile is chosen.
        if (own || self.admin) && !app.can_isolate() {
            return Err(t("Tuhle aplikaci spouští jen samotný Windows, bez profilu a bez práv správce.", "Only Windows itself can start this app, without a profile and without administrator rights.").into());
        }
        let target = app.launch_target(own || self.admin).ok_or("Program")?;
        Ok((app.clone(), target, own.then(|| self.profile.clone())))
    }
    fn start(&mut self, ctx: &Context, en: bool) {
        let (app, target, profile) = match self.choice(en) {
            Ok(choice) => choice,
            Err(e) => return self.say(Err(e)),
        };
        let admin = self.admin;
        let what = format!("{target:?} {profile:?} {admin}");
        if self.busy || self.last.as_ref().is_some_and(|(last, at)| *last == what && at.elapsed() < AGAIN) {
            return;
        }
        self.last = Some((what, Instant::now()));
        self.later(ctx, move || {
            let started = launch::launch(&Request { target: &target, profile: profile.as_deref(), admin })?;
            let name = app.name + &profile.map(|p| format!(" · {p}")).unwrap_or_default();
            Ok(match started {
                Started::Process(_) => format!("{} {name}", tr(en, "Spuštěno:", "Started")),
                Started::Elevated => format!("{} {name}", tr(en, "Spuštěno jako správce:", "Started as administrator:")),
            })
        });
    }
    fn shortcut(&mut self, ctx: &Context, en: bool) {
        match self.choice(en) {
            Ok((app, target, profile)) => {
                let admin = self.admin;
                self.later(ctx, move || {
                    let path = shortcut::create_on_desktop(&app.name, &Request { target: &target, profile: profile.as_deref(), admin })?;
                    let name = path.file_stem().unwrap_or_default().to_string_lossy().into_owned();
                    Ok(format!("{} {name}", tr(en, "Na ploše je", "On the desktop:")))
                });
            }
            Err(e) => self.say(Err(e)),
        }
    }
    fn create(&mut self, en: bool) {
        let name = self.name.clone().unwrap_or_default().trim().to_owned();
        let made = profile::dir(&profile::root(), &name).and_then(|dir| std::fs::create_dir_all(dir).map_err(|e| e.to_string()));
        if let Err(e) = made {
            return self.say(Err(e));
        }
        self.refresh();
        // Windows ignores case, so "Work" may be the existing "work".
        self.profile = self.profiles.iter().find(|p| p.eq_ignore_ascii_case(&name)).cloned().unwrap_or_default();
        self.name = None;
        self.say(Ok(tr(en, "Profil je připravený. Při prvním spuštění se v programu přihlas.", "The profile is ready. Sign in when the program starts for the first time.").into()));
    }
    fn profile_ui(&mut self, ui: &mut Ui, en: bool) {
        let t = |a, b| tr(en, a, b);
        let width = ui.available_width();
        let row = ui.allocate_space(vec2(width, 32.)).1;
        let side = if controls::compact(ui) { 66. } else { 96. };
        if let Some(mut name) = self.name.take() {
            let field = row.with_max_x(row.right() - 2. * (side + 5.));
            let edit = controls::place(ui, field, TextEdit::singleline(&mut name).char_limit(64).margin(Margin::symmetric(10, 6)).hint_text(t("Název, například prace", "Name, for example work")));
            if name.is_empty() && self.message.is_empty() {
                edit.request_focus();
            }
            let enter = edit.lost_focus() && ui.input(|i| i.key_pressed(Key::Enter));
            let ok = Rect::from_min_size(pos2(field.right() + 5., row.top()), vec2(side, 32.));
            let create = controls::button(ui, ok, t("Vytvořit", "Create"), true, true).clicked();
            let cancel = controls::choice(ui, ok.translate(vec2(side + 5., 0.)), t("Zrušit", "Cancel"), false).clicked();
            if !cancel {
                self.name = Some(name);
            }
            if enter || create {
                self.create(en);
            }
            return;
        }
        let own = !self.profile.is_empty();
        let buttons = if own { 2. } else { 1. };
        let combo = row.with_max_x(row.right() - buttons * (side + 5.));
        let mut options = vec![(String::new(), t("Moje běžná data", "My normal data").to_owned())];
        options.extend(self.profiles.iter().map(|p| (p.clone(), format!("{} {p}", t("Profil", "Profile")))));
        let before = self.profile.clone();
        controls::combo(ui, combo, "isolate-profile", "", &mut self.profile, &options);
        if before != self.profile {
            self.delete = false;
        }
        let first = Rect::from_min_size(pos2(combo.right() + 5., row.top()), vec2(side, 32.));
        if controls::choice(ui, first, t("Nový", "New"), false).clicked() {
            (self.name, self.delete) = (Some(String::new()), false);
            self.message.clear();
        }
        if own && controls::choice(ui, first.translate(vec2(side + 5., 0.)), t("Smazat", "Delete"), self.delete).clicked() {
            self.delete = !self.delete;
        }
        if self.delete {
            ui.colored_label(RED, format!("{} {}", t("Smazat přihlášení a nastavení v profilu", "Delete the logins and settings in the profile"), self.profile));
            controls::hint(ui, t("Tvoje dokumenty a stažené soubory zůstanou. Nejdřív zavři programy z tohoto profilu.", "Your documents and downloads stay. Close the programs of this profile first."));
            let row = ui.allocate_space(vec2(width, 32.)).1;
            let half = (width - 5.) / 2.;
            let sure = ui.add_enabled_ui(!self.busy, |ui| controls::choice(ui, row.with_max_x(row.left() + half), t("Ano, smazat", "Yes, delete"), false).clicked()).inner;
            if controls::choice(ui, row.with_min_x(row.right() - half), t("Zrušit", "Cancel"), false).clicked() {
                self.delete = false;
            }
            if sure {
                let name = self.profile.clone();
                self.later(ui.ctx(), move || {
                    profile::remove(&profile::root(), &name)?;
                    Ok(format!("{} {name}", tr(en, "Smazáno:", "Deleted")))
                });
            }
        }
    }
    fn list_ui(&mut self, ui: &mut Ui, en: bool) -> bool {
        let found = self.found();
        let small = controls::compact(ui);
        let mut start = false;
        let height = (ui.ctx().screen_rect().height() - if small { 150. } else { 420. }).max(ROW * 3.5);
        ScrollArea::vertical().id_salt(("isolate", &self.query)).max_height(height).auto_shrink([false, true]).show_rows(ui, ROW - ui.spacing().item_spacing.y, found.len(), |ui, range| {
            ui.spacing_mut().item_spacing.y = 0.;
            for &i in &found[range] {
                let app = &self.apps[i];
                let (rect, response) = ui.allocate_exact_size(vec2(ui.available_width(), ROW), Sense::click());
                let active = self.selected.as_ref() == Some(&app.icon_source);
                let over = controls::hover(ui.ctx(), response.id, response.hovered() || active);
                ui.painter().rect_filled(rect, 8, Color32::WHITE.gamma_multiply(over * if active { 0.1 } else { 0.05 }));
                let picture = Rect::from_center_size(rect.left_center() + vec2(22., 0.), Vec2::splat(24.));
                if let Some(icon) = self.icons.get(&app.icon_source) {
                    ui.painter().image(icon.id(), picture, Rect::from_min_max(Pos2::ZERO, pos2(1., 1.)), Color32::WHITE);
                } else if self.asked.insert(app.icon_source.clone()) && let Some(ask) = &self.ask {
                    let _ = ask.send(app.icon_source.clone());
                }
                let mut right = rect.right() - 10.;
                if !app.can_isolate() {
                    let note = controls::single_line(ui, tr(en, "bez profilu", "no profile"), controls::font(12., false), MUTED, 90.);
                    right -= note.size().x;
                    ui.painter().galley(pos2(right, rect.center().y - note.size().y / 2.), note, MUTED);
                }
                let name = controls::single_line(ui, &app.name, controls::font(14., active), if active { green() } else { TEXT }, right - picture.right() - 20.);
                ui.painter().galley(pos2(picture.right() + 10., rect.center().y - name.size().y / 2.), name, TEXT);
                response.widget_info(|| WidgetInfo::selected(WidgetType::SelectableLabel, true, active, &app.name));
                if response.clicked() {
                    self.selected = Some(app.icon_source.clone());
                    self.message.clear();
                }
                start |= response.double_clicked();
            }
        });
        if found.is_empty() {
            ui.colored_label(MUTED, if self.loading { tr(en, "Hledám programy…", "Looking for programs…") } else { tr(en, "Nic nenalezeno. Program můžeš vybrat ručně.", "Nothing found. You can choose the program file.") });
        }
        start
    }
    pub fn ui(&mut self, ui: &mut Ui, en: bool) {
        let t = |a, b| tr(en, a, b);
        let ctx = ui.ctx().clone();
        if self.link.is_none() {
            self.open(&ctx);
        }
        self.receive(&ctx);
        if let Some(path) = ui.input(|i| i.raw.dropped_files.iter().find_map(|f| f.path.clone())) {
            self.add(path);
        }
        controls::hint(ui, t(
            "Spusť program podruhé s jiným účtem. Profil má vlastní přihlášení a nastavení, tvoje soubory zůstávají stejné.",
            "Open a program a second time with another account. A profile has its own logins and settings, your files stay the same.",
        ));
        self.profile_ui(ui, en);
        let width = ui.available_width();
        let row = ui.allocate_space(vec2(width, 32.)).1;
        let browse = row.with_min_x(row.right() - if controls::compact(ui) { 66. } else { 96. });
        let search = controls::place(ui, row.with_max_x(browse.left() - 5.), TextEdit::singleline(&mut self.query).margin(Margin::symmetric(10, 6)).hint_text(t("Hledat program…", "Search programs…")));
        if search.changed() {
            // The best hit is chosen, so Enter starts what is on top.
            self.selected = self.found().first().filter(|_| !self.query.trim().is_empty()).map(|&i| self.apps[i].icon_source.clone());
        }
        let mut start = search.lost_focus() && ui.input(|i| i.key_pressed(Key::Enter)) && self.selected.is_some();
        if controls::choice(ui, browse, t("Soubor", "File"), false).clicked()
            && let Some(path) = rfd::FileDialog::new().add_filter(t("Programy", "Programs"), &["exe", "lnk", "bat", "cmd"]).pick_file()
        {
            self.add(path);
        }
        start |= self.list_ui(ui, en);
        controls::checkbox(ui, &mut self.admin, t("Spustit jako správce", "Run as administrator"));
        let row = ui.allocate_space(vec2(width, 34.)).1;
        let half = (width - 5.) / 2.;
        let ready = self.selected.is_some() && !self.busy;
        ui.add_enabled_ui(ready, |ui| {
            start |= controls::button(ui, row.with_max_x(row.left() + half), if self.busy { "…" } else { t("Spustit", "Start") }, true, true).clicked();
        });
        // A shortcut without a profile or administrator would be a normal one.
        ui.add_enabled_ui(ready && (self.admin || !self.profile.is_empty()), |ui| {
            if controls::choice(ui, row.with_min_x(row.right() - half), t("Zástupce na plochu", "Desktop shortcut"), false).clicked() {
                self.shortcut(&ctx, en);
            }
        });
        if start {
            self.start(&ctx, en);
        }
        if !self.message.is_empty() {
            ui.colored_label(if self.failed { RED } else { layout::green() }, &self.message);
        }
    }
}

#[cfg(test)]
impl Panel {
    /// Example programs for the preview, without a look at this PC.
    pub fn demo(&mut self) {
        let app = |name: &str, direct: bool| App {
            name: name.into(),
            detail: String::new(),
            target: direct.then(|| Target { exe: format!(r"C:\{name}\{name}.exe").into(), args: String::new(), cwd: None }),
            app_id: (!direct).then(|| name.into()),
            icon_source: name.into(),
        };
        *self = Self {
            link: Some(channel()),
            apps: vec![app("Browser", true), app("Calculator", false), app("Chat", true), app("Editor", true), app("Mail with a long name that does not fit into a narrow window at all", true), app("Music", true)],
            profiles: vec!["alt".into(), "work".into()],
            profile: "work".into(),
            selected: Some("Chat".into()),
            ..Default::default()
        };
    }
}
#[test]
fn a_shortcut_starts_exactly_what_was_chosen() {
    let target = Target { exe: r"C:\My Apps\a.exe".into(), args: r#"--start "x y.exe""#.into(), cwd: Some(r"C:\My Apps\".into()) };
    for (profile, admin) in [(Some("work"), true), (None, true), (Some("a-1"), false), (Some("--admin"), false)] {
        let line = launch::command_line(&Request { target: &target, profile, admin }, true);
        let args: Vec<OsString> = launch::split(&line).into_iter().map(Into::into).collect();
        assert_eq!(args[0], ARGUMENT);
        let read = order(&args[1..]).unwrap();
        assert_eq!((&read.target, read.profile.as_deref(), read.admin), (&target, profile, admin));
    }
}
/// Finds the programs of this PC and prints only numbers and times.
#[test]
#[ignore = "Looks for the programs on this PC"]
fn programs_and_icons_load_quickly() {
    let start = Instant::now();
    let apps = apps::discover().unwrap();
    println!("{} programs, {} with profiles, {:?}", apps.len(), apps.iter().filter(|a| a.can_isolate()).count(), start.elapsed());
    win::com_init();
    let start = Instant::now();
    let icons = apps.iter().take(20).filter(|a| win::icon_rgba(&a.icon_source, ICON).is_some()).count();
    println!("{icons} of 20 icons, {:?}", start.elapsed());
    assert!(apps.len() > 10 && icons > 10);
}
#[test]
fn wrong_orders_are_refused() {
    let read = |line: &[&str]| order(&line.iter().map(OsString::from).collect::<Vec<_>>());
    for line in [&["run"][..], &["remove", "work"], &["run", "work"], &["run", r"..\x", r"C:\a.exe"], &["run", "--other", "work", r"C:\a.exe"], &["run", "work", "a.exe"]] {
        assert!(read(line).is_err(), "{line:?}");
    }
}
#[test]
fn a_profile_never_falls_back_to_the_normal_login() {
    let mut panel = Panel::default();
    panel.demo();
    assert!(panel.choice(true).is_ok_and(|c| c.2.as_deref() == Some("work")));
    panel.selected = Some("Calculator".into());
    assert!(panel.choice(true).is_err());
    panel.profile.clear();
    assert!(panel.choice(true).is_ok());
    panel.query = "ch".into();
    assert_eq!(panel.found(), [2]);
}
