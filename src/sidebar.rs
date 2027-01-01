//! The side bar: a small handle on the edge of the screen. A click or a shortcut
//! opens a small grid of chosen tools above all windows, also while QUANT is in the tray.
use super::*;
use desktop::{drawing, main_display, paint, scale_at, wide, write_on};
use layout::tr;
use std::ptr::{null, null_mut};
use windows_sys::Win32::{
    Foundation::HWND,
    Graphics::Gdi::DT_SINGLELINE,
    System::{LibraryLoader::GetModuleHandleW, Threading::GetCurrentThreadId},
    UI::{
        Input::KeyboardAndMouse::{GetAsyncKeyState, ReleaseCapture, SetCapture, VK_ESCAPE, VK_LBUTTON, VK_RBUTTON},
    },
};

/// Asks the thread of the bar to open or close the list.
const TOGGLE: u32 = WM_APP + 1;
const SETTINGS: &str = "sidebar";
/// The last tile. It opens QUANT to pick more tools.
const MORE: &str = "tools";
/// Handle size at 100 % scale.
const HANDLE: (i32, i32) = (14, 84);
/// Side of a square, the space between them and around them, and the line with the name.
const SQUARE: i32 = 52;
const GAP: i32 = 6;
const PAD: i32 = 12;
const NAME: i32 = 30;
/// Squares next to each other. A very long list gets more.
const COLUMNS: usize = 3;

/// The bar keeps its own file, as the main window does nothing while it is hidden.
#[derive(Serialize, Deserialize, Clone, PartialEq, Debug)]
#[serde(default)]
struct Settings {
    on: bool,
    tools: Vec<String>,
    /// Middle of the handle on the screen. The nearer side edge counts.
    at: Option<[i32; 2]>,
}
impl Default for Settings {
    fn default() -> Self {
        let tools = [
            "screenshot", "capture", "clipping", "ocr", "translate", "finder", "mixer", "microphone", "watch",
            "clicker", "clipboard",
        ];
        Self { on: false, tools: tools.map(str::to_owned).to_vec(), at: None }
    }
}
struct Shared {
    settings: Option<Settings>,
    en: bool,
    thread: u32,
    started: bool,
}
static SHARED: Mutex<Shared> = Mutex::new(Shared { settings: None, en: false, thread: 0, started: false });
impl Shared {
    fn settings(&mut self) -> &mut Settings {
        self.settings.get_or_insert_with(|| {
            let file = fs::read(dir().join(format!("{SETTINGS}.json")));
            file.ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default()
        })
    }
}
/// Changes the settings, saves them and shows the result.
fn change(app: &AppHandle, work: impl FnOnce(&mut Settings)) -> Result<()> {
    let mut shared = SHARED.lock().unwrap();
    let settings = shared.settings();
    work(settings);
    let saved = if app.hwnd == 0 { Ok(()) } else { write(SETTINGS, settings) };
    wake(app, &mut shared, false);
    saved
}
fn wake(app: &AppHandle, shared: &mut Shared, toggle: bool) {
    if app.hwnd == 0 {
        return;
    }
    if shared.thread != 0 {
        unsafe { PostThreadMessageW(shared.thread, if toggle { TOGGLE } else { WM_NULL }, 0, 0) };
    } else if (toggle || shared.settings().on) && !shared.started {
        shared.started = true;
        let app = app.clone();
        std::thread::spawn(move || run(app, toggle));
    }
}
pub fn configure(app: &AppHandle, en: bool) {
    let mut shared = SHARED.lock().unwrap();
    shared.en = en;
    wake(app, &mut shared, false);
}
/// The shortcut. It also works while the handle is switched off.
pub fn toggle(app: &AppHandle) {
    wake(app, &mut SHARED.lock().unwrap(), true);
}
pub fn has(id: &str) -> bool {
    SHARED.lock().unwrap().settings().tools.iter().any(|t| t == id)
}
/// Adds or removes a tool. The first added tool also shows the handle.
pub fn set(app: &AppHandle, id: &str, add: bool) -> Result<()> {
    change(app, |s| {
        s.tools.retain(|t| t != id);
        if add {
            s.tools.push(id.into());
            s.on = true;
        }
    })
}
pub fn switch_ui(ui: &mut Ui, app: &AppHandle, en: bool) -> Result<()> {
    let mut on = SHARED.lock().unwrap().settings().on;
    let hint = tr(
        en,
        "Úchyt na kraji obrazovky s tvými nástroji. Přetáhni ho, kam chceš. Nástroj přidáš pravým tlačítkem.",
        "A handle on the edge of the screen with your tools. Drag it anywhere. Right-click a tool to add it.",
    );
    if controls::setting(ui, &mut on, tr(en, "Postranní lišta", "Side bar"), hint, false) {
        return change(app, |s| s.on = on);
    }
    Ok(())
}

/// Display and side for a handle at this point.
fn edge(at: Option<[i32; 2]>, screens: &[RECT]) -> (RECT, bool, i32) {
    let main = main_display(screens);
    let Some([x, y]) = at else { return (main, false, (main.top + main.bottom) / 2) };
    let on = screens.iter().find(|r| x >= r.left && x < r.right && y >= r.top && y < r.bottom);
    let r = on.copied().unwrap_or(main);
    (r, x < (r.left + r.right) / 2, y)
}
/// Columns and rows for all squares, so that they fit on the display.
fn grid(count: usize, height: i32, scale: f32) -> (usize, usize) {
    let step = ((SQUARE + GAP) as f32 * scale) as i32;
    let space = height * 9 / 10 - ((PAD + NAME) as f32 * scale) as i32;
    let most = (space / step.max(1)).max(1) as usize;
    let columns = count.div_ceil(most).max(COLUMNS.min(count));
    (columns, count.div_ceil(columns))
}

/// Draws SVG shapes as premultiplied BGRA pixels.
fn render(shapes: String, (w, h): (i32, i32), scale: f32) -> Option<Vec<u8>> {
    let (width, height) = (w as f32 / scale, h as f32 / scale);
    let xml = format!(r#"<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}">{shapes}</svg>"#);
    let tree = resvg::usvg::Tree::from_str(&xml, &Default::default()).ok()?;
    let mut map = resvg::tiny_skia::Pixmap::new(w as u32, h as u32)?;
    resvg::render(&tree, resvg::tiny_skia::Transform::from_scale(scale, scale), &mut map.as_mut());
    Some(map.data().chunks_exact(4).flat_map(|p| [p[2], p[1], p[0], p[3]]).collect())
}
/// Whether a mouse button is down anywhere on the screen.
fn mouse_down() -> bool {
    [VK_LBUTTON, VK_RBUTTON].iter().any(|k| unsafe { GetAsyncKeyState(i32::from(*k)) } < 0)
}
/// Whether a button went down since the last look. Also notes when it is up again.
fn new_click(held: &mut bool, down: bool) -> bool {
    !std::mem::replace(held, down) && down
}
struct Bar {
    window: HWND,
    app: AppHandle,
    en: bool,
    settings: Settings,
    scale: f32,
    open: bool,
    hover: Option<usize>,
    /// Mouse and window position when the button went down on the handle.
    from: Option<(POINT, POINT)>,
    moved: bool,
    /// Shape of the list: columns and rows.
    shape: (usize, usize),
    /// The open list without a marked tile, so a moving mouse redraws only one tile.
    plain: Option<(i32, i32, Vec<u8>)>,
    /// The tile under the mouse when the button went down.
    pressed: Option<usize>,
    /// A mouse button was down at the last look, so it is no new click.
    held: bool,
    /// The window that had the focus before the list opened.
    before: HWND,
}
impl Bar {
    fn create(app: &AppHandle, settings: Settings, en: bool) -> Option<Box<Self>> {
        unsafe {
            let class = WNDCLASSW {
                // The second press of a double click on the handle must not pick a tool.
                style: CS_DBLCLKS,
                lpfnWndProc: Some(bar_proc),
                hInstance: GetModuleHandleW(null()),
                hCursor: LoadCursorW(null_mut(), IDC_HAND),
                lpszClassName: windows_sys::w!("QUANTSideBar"),
                ..Default::default()
            };
            RegisterClassW(&class);
            let window = CreateWindowExW(
                WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE,
                class.lpszClassName, null(), WS_POPUP, 0, 0, 0, 0,
                null_mut(), null_mut(), class.hInstance, null(),
            );
            if window.is_null() {
                return None;
            }
            desktop::hide_and_layer(window);
            let mut bar = Box::new(Self {
                window, app: app.clone(), en, settings, scale: 1.,
                open: false, hover: None, from: None, moved: false, shape: (1, 1),
                plain: None, pressed: None, held: false, before: null_mut(),
            });
            SetWindowLongPtrW(window, GWLP_USERDATA, &mut *bar as *mut Self as isize);
            Some(bar)
        }
    }
    fn px(&self, n: i32) -> i32 {
        (n as f32 * self.scale) as i32
    }
    fn ids(&self) -> impl Iterator<Item = &str> {
        self.settings.tools.iter().map(String::as_str).chain([MORE])
    }
    fn draw(&mut self) {
        // The mouse holds the handle. It gets its place when it is released.
        if self.from.is_some() && self.moved {
            return;
        }
        let (screen, left, middle) = edge(self.settings.at, &monitors());
        let scale = scale_at(POINT { x: (screen.left + screen.right) / 2, y: (screen.top + screen.bottom) / 2 });
        if self.scale != scale {
            (self.scale, self.plain) = (scale, None);
        }
        let image = if self.open { self.list(screen.bottom - screen.top) } else { self.handle(left) };
        let Some((w, h, pixels)) = image else { return };
        let gap = if self.open { self.px(GAP) } else { 0 };
        let x = if left { screen.left + gap } else { screen.right - w - gap };
        let y = (middle - h / 2).clamp(screen.top, (screen.bottom - h).max(screen.top));
        paint(self.window, w, h, &pixels, Some(POINT { x, y }));
        unsafe { ShowWindow(self.window, if self.open || self.settings.on { SW_SHOWNOACTIVATE } else { SW_HIDE }) };
    }
    fn handle(&self, left: bool) -> Option<(i32, i32, Vec<u8>)> {
        let (w, h) = (self.px(HANDLE.0), self.px(HANDLE.1));
        // A slim pill on the edge. It grows a little under the mouse.
        let wide = if self.hover.is_some() { 14. } else { 9. };
        let opacity = if self.hover.is_some() { 0.98 } else { 0.8 };
        // The outer half of the pill lies outside the window.
        let start = if left { -12.5 } else { 14.5 - wide };
        let line = if left { wide / 2. - 1.5 } else { 14. - wide / 2. - 1.5 };
        let shape = format!(
            r##"<rect x="{start}" y=".5" width="{}" height="83" rx="8" fill="#151518" fill-opacity="{opacity}" stroke="#fff" stroke-opacity=".18"/><rect x="{line}" y="26" width="3" height="32" rx="1.5" fill="#62ebac"/>"##,
            wide + 12.,
        );
        Some((w, h, render(shape, (w, h), self.scale)?))
    }
    fn list(&mut self, height: i32) -> Option<(i32, i32, Vec<u8>)> {
        let (w, h, mut out) = match &self.plain {
            Some(plain) => plain.clone(),
            None => {
                let plain = self.plain_list(height)?;
                self.plain.insert(plain).clone()
            }
        };
        if let Some(i) = self.hover {
            self.add_square(&mut out, w, i, true);
        }
        let name = self.name(self.hover);
        let side = self.px(PAD);
        let area = RECT { left: side, top: h - self.px(NAME), right: w - side, bottom: h };
        write_on(&mut out, (w, h), area, &name, 12. * self.scale, DT_SINGLELINE)?;
        Some((w, h, out))
    }
    /// The line below the squares. The first nine tools also have a number key.
    fn name(&self, i: Option<usize>) -> String {
        let Some((i, id)) = i.and_then(|i| Some((i, self.ids().nth(i)?))) else { return "QUANT".into() };
        let items = catalog(self.en);
        let title = match items.iter().find(|v| v["id"] == id).and_then(|v| v["title"].as_str()) {
            Some(title) => title,
            None => tr(self.en, "Všechny nástroje", "All tools"),
        };
        if i < 9 { format!("{}  ·  {title}", i + 1) } else { title.into() }
    }
    fn plain_list(&mut self, height: i32) -> Option<(i32, i32, Vec<u8>)> {
        let count = self.ids().count();
        self.shape = grid(count, height, self.scale);
        let (columns, rows) = self.shape;
        let (pad, gap, square) = (self.px(PAD), self.px(GAP), self.px(SQUARE));
        let w = 2 * pad + columns as i32 * (square + gap) - gap;
        let h = pad + rows as i32 * (square + gap) - gap + self.px(NAME);
        // One backdrop, so the gaps catch the mouse as well.
        let mut out = render(
            r##"<rect x=".5" y=".5" width="{w}" height="{h}" rx="18" fill="#0b0b0e" fill-opacity=".97" stroke="#fff" stroke-opacity=".12"/>"##
                .replace("{w}", &(w as f32 / self.scale - 1.).to_string())
                .replace("{h}", &(h as f32 / self.scale - 1.).to_string()),
            (w, h),
            self.scale,
        )?;
        (0..count).for_each(|i| self.add_square(&mut out, w, i, false));
        Some((w, h, out))
    }
    /// Draws one square over the picture of the list, which is `w` pixels wide.
    fn add_square(&self, out: &mut [u8], w: i32, i: usize, lit: bool) {
        let Some(shapes) = self.ids().nth(i).and_then(drawing) else { return };
        // The same white mark as in the menu of the window.
        let (fill, ink, accent) = if lit { ("#ecebf1", "#0b0b0e", "#0b0b0e") } else { ("#17171b", "#dcdce3", "#62ebac") };
        let side = self.px(SQUARE);
        let picture = format!(
            r##"<rect x=".5" y=".5" width="{0}" height="{0}" rx="11" fill="{fill}" stroke="#fff" stroke-opacity=".08"/><g transform="translate(14 14)" color="{accent}" fill="none" stroke="{ink}" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">{shapes}</g>"##,
            SQUARE - 1,
        );
        let Some(pixels) = render(picture, (side, side), self.scale) else { return };
        let (pad, step) = (self.px(PAD), side + self.px(GAP));
        let (x, y) = (pad + (i % self.shape.0) as i32 * step, pad + (i / self.shape.0) as i32 * step);
        for (row, line) in pixels.chunks_exact(side as usize * 4).enumerate() {
            let start = (((y + row as i32) * w + x) * 4) as usize;
            for (under, over) in out[start..start + line.len()].chunks_exact_mut(4).zip(line.chunks_exact(4)) {
                for (u, o) in under.iter_mut().zip(over) {
                    *u = (u32::from(*o) + u32::from(*u) * (255 - u32::from(over[3])) / 255).min(255) as u8;
                }
            }
        }
    }
    /// The tile under a point inside the list.
    fn hit(&self, x: i32, y: i32) -> Option<usize> {
        let (pad, gap, size) = (self.px(PAD), self.px(GAP), self.px(SQUARE));
        let along = |n: i32, most: usize| {
            let i = usize::try_from((n - pad).div_euclid(size + gap)).ok()?;
            (i < most && (n - pad).rem_euclid(size + gap) < size).then_some(i)
        };
        let i = along(x, self.shape.0)? + along(y, self.shape.1)? * self.shape.0;
        (i <= self.settings.tools.len()).then_some(i)
    }
    fn show(&mut self, open: bool) {
        if self.open == open {
            return;
        }
        (self.open, self.hover, self.pressed, self.plain) = (open, None, None, None);
        unsafe {
            // The shortcut also works while the handle is being dragged.
            if self.from.take().is_some() {
                ReleaseCapture();
            }
            if open {
                (self.held, self.before) = (mouse_down(), GetForegroundWindow());
                self.draw();
                // A game may have moved itself above the handle since.
                SetWindowPos(self.window, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
                // With the focus the number keys work, and a game lets the mouse go.
                SetForegroundWindow(self.window);
                SetTimer(self.window, 1, 40, None);
            } else {
                KillTimer(self.window, 1);
                // The game or program from before goes on, and a recording of the active window finds it.
                if !self.before.is_null() && GetForegroundWindow() == self.window {
                    SetForegroundWindow(self.before);
                }
                self.draw();
            }
        }
    }
    fn choose(&mut self, i: usize) {
        let Some(id) = self.ids().nth(i).map(str::to_owned) else { return };
        if !matches!(id.as_str(), "capture" | "clipping" | "screenshot") {
            // QUANT itself comes to the front.
            self.before = null_mut();
        }
        self.show(false);
        if id == MORE {
            self.app.visible(true);
        } else {
            desktop::act(&self.app, &id);
        }
    }
    fn save(&self, work: impl FnOnce(&mut Settings)) {
        if let Err(e) = change(&self.app, work) {
            let _ = self.app.emit("capture-warning", e);
        }
    }
}
unsafe extern "system" fn bar_proc(h: HWND, msg: u32, w: usize, l: isize) -> isize {
    unsafe {
        let data = GetWindowLongPtrW(h, GWLP_USERDATA) as *mut Bar;
        if data.is_null() {
            return DefWindowProcW(h, msg, w, l);
        }
        let bar = &mut *data;
        let (x, y) = (i32::from(l as i16), i32::from((l >> 16) as i16));
        let mut at = POINT::default();
        GetCursorPos(&mut at);
        match msg {
            WM_MOUSEACTIVATE => return MA_NOACTIVATE as isize,
            WM_KEYDOWN if bar.open => {
                match w as u16 {
                    VK_ESCAPE => bar.show(false),
                    // The number row and the number pad.
                    key @ (0x31..=0x39 | 0x61..=0x69) => bar.choose(usize::from(key & 0x0f) - 1),
                    _ => {}
                }
                return 0;
            }
            // A quick click elsewhere or Alt+Tab. The other window keeps the focus.
            WM_ACTIVATE if w & 0xffff == WA_INACTIVE as usize && bar.open => {
                bar.before = null_mut();
                bar.show(false);
            }
            WM_TIMER => {
                let mut r = RECT::default();
                GetWindowRect(h, &mut r);
                let inside = at.x >= r.left && at.x < r.right && at.y >= r.top && at.y < r.bottom;
                if bar.from.is_some() {
                    return 0;
                }
                let click = new_click(&mut bar.held, mouse_down());
                // Windows may refuse the focus to a background app. Escape still works.
                let escape = GetForegroundWindow() != h && GetAsyncKeyState(i32::from(VK_ESCAPE)) < 0;
                if bar.open && (!inside && click || escape) {
                    bar.show(false);
                } else if !inside && bar.hover.take().is_some() {
                    bar.draw();
                }
                if !bar.open && bar.hover.is_none() {
                    KillTimer(h, 1);
                }
                return 0;
            }
            WM_MOUSEMOVE => {
                if let Some((from, start)) = bar.from {
                    bar.moved |= (at.x - from.x).abs().max((at.y - from.y).abs()) > 4;
                    if bar.moved {
                        SetWindowPos(h, null_mut(), start.x + at.x - from.x, start.y + at.y - from.y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
                    }
                    return 0;
                }
                let hover = if bar.open { bar.hit(x, y) } else { Some(0) };
                if bar.hover != hover {
                    bar.hover = hover;
                    bar.draw();
                    SetTimer(h, 1, 40, None);
                }
                return 0;
            }
            WM_LBUTTONDOWN if bar.open => {
                bar.pressed = bar.hit(x, y);
                return 0;
            }
            WM_LBUTTONDOWN | WM_LBUTTONDBLCLK if !bar.open => {
                let mut r = RECT::default();
                GetWindowRect(h, &mut r);
                bar.from = Some((at, POINT { x: r.left, y: r.top }));
                bar.moved = false;
                SetCapture(h);
                return 0;
            }
            WM_LBUTTONUP if bar.open => {
                let pressed = bar.pressed.take();
                if let Some(i) = bar.hit(x, y).filter(|i| pressed == Some(*i)) {
                    bar.choose(i);
                }
                return 0;
            }
            WM_LBUTTONUP if bar.from.take().is_some() => {
                ReleaseCapture();
                if bar.moved {
                    bar.settings.at = Some([at.x, at.y]);
                    bar.save(|s| s.at = Some([at.x, at.y]));
                    bar.draw();
                } else {
                    bar.show(true);
                }
                return 0;
            }
            // Another window took the mouse during a drag: back to the edge.
            WM_CAPTURECHANGED => {
                if bar.from.take().is_some() && bar.moved {
                    bar.draw();
                }
            }
            WM_RBUTTONUP => {
                let chosen = bar.open.then(|| bar.hit(x, y)).flatten().and_then(|i| bar.settings.tools.get(i).cloned());
                let Some(id) = chosen else { return 0 };
                let label = wide(tr(bar.en, "Odebrat z lišty", "Remove from side bar"));
                // The menu reaches over the edge of the list. A click there is not one elsewhere.
                KillTimer(h, 1);
                // It also handles other messages of this window, so nothing is borrowed meanwhile.
                let remove = desktop::popup_menu(h, &[&label]) == 1;
                let bar = &mut *data;
                if remove {
                    bar.save(|s| s.tools.retain(|t| *t != id));
                }
                if bar.open {
                    bar.held = mouse_down();
                    SetTimer(h, 1, 40, None);
                }
                return 0;
            }
            WM_DISPLAYCHANGE => {
                bar.plain = None;
                bar.draw();
            }
            // `draw` already knows the new scale when it moves the bar itself.
            WM_DPICHANGED => {
                if (w & 0xffff) as f32 / 96. != bar.scale {
                    bar.draw();
                }
                return 0;
            }
            _ => {}
        }
        DefWindowProcW(h, msg, w, l)
    }
}
fn run(app: AppHandle, open: bool) {
    unsafe {
        // Makes the message queue, then other threads may wake this one.
        let mut msg = MSG::default();
        PeekMessageW(&mut msg, null_mut(), 0, 0, PM_NOREMOVE);
        SetTimer(null_mut(), 0, 3000, None);
        let (settings, en) = {
            let mut shared = SHARED.lock().unwrap();
            shared.thread = GetCurrentThreadId();
            (shared.settings().clone(), shared.en)
        };
        let Some(mut bar) = Bar::create(&app, settings, en) else {
            // The next shortcut tries again.
            let mut shared = SHARED.lock().unwrap();
            (shared.thread, shared.started) = (0, false);
            return;
        };
        bar.draw();
        bar.show(open);
        while !app.quit.load(SeqCst) && GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
            if msg.hwnd.is_null() && msg.message == TOGGLE {
                let open = !bar.open;
                bar.show(open);
            }
            DispatchMessageW(&msg);
            // Changes arrive as messages without a window. Mouse moves need no look.
            if !msg.hwnd.is_null() {
                continue;
            }
            let (settings, en) = {
                let mut shared = SHARED.lock().unwrap();
                (shared.settings().clone(), shared.en)
            };
            if bar.settings != settings || bar.en != en {
                (bar.settings, bar.en, bar.plain) = (settings, en, None);
                bar.draw();
            }
        }
        SetWindowLongPtrW(bar.window, GWLP_USERDATA, 0);
        DestroyWindow(bar.window);
    }
}

#[test]
fn the_nearer_edge_is_used() {
    let r = |left, right| RECT { left, top: 0, right, bottom: 1000 };
    let screens = [r(1000, 3000), r(0, 1000)];
    let at = |p| {
        let (screen, left, y) = edge(p, &screens);
        (screen.left, left, y)
    };
    assert_eq!(at(None), (0, false, 500));
    assert_eq!(at(Some([10, 90])), (0, true, 90));
    assert_eq!(at(Some([2900, 90])), (1000, false, 90));
    // The display with the handle is gone.
    assert_eq!(at(Some([9000, 90])), (0, false, 90));
}
#[test]
fn every_press_is_a_new_click() {
    let mut held = true;
    // The press that opened the list, its release, then two more clicks.
    let seen = [true, false, true, true, false, true].map(|down| new_click(&mut held, down));
    assert_eq!(seen, [false, false, true, false, false, true]);
}
#[test]
fn many_tools_use_more_columns() {
    assert_eq!(grid(1, 1080, 1.), (1, 1));
    assert_eq!(grid(12, 1080, 1.), (3, 4));
    assert_eq!(grid(100, 1080, 1.), (7, 15));
    assert_eq!(grid(5, 80, 2.), (5, 1));
}
/// Every square is drawn and found again at its place. `QUANT_TILES` saves the picture.
#[test]
fn squares_are_where_the_mouse_finds_them() {
    let app = headless::mock().a;
    let mut bar = Bar::create(&app, Settings::default(), true).unwrap();
    for scale in [1., 1.5] {
        (bar.scale, bar.plain, bar.hover) = (scale, None, None);
        let (w, h, plain) = bar.list(1080).unwrap();
        let count = bar.ids().count();
        assert_eq!((count, bar.shape), (12, (3, 4)));
        for i in 0..count {
            let at = |n: usize| bar.px(PAD) + n as i32 * (bar.px(SQUARE) + bar.px(GAP)) + 10;
            let (x, y) = (at(i % 3), at(i / 3));
            assert_eq!(bar.hit(x, y), Some(i));
            bar.hover = Some(i);
            let lit = bar.list(1080).unwrap().2;
            let pixel = ((y * w + x) * 4) as usize;
            assert!(plain[pixel] < 60 && lit[pixel] > 200, "{i}");
        }
        assert_eq!(bar.hit(1, 1), None);
        assert_eq!(bar.hit(w / 2, h - 3), None);
        if let Some(folder) = std::env::var_os("QUANT_TILES") {
            bar.hover = Some(4);
            let (w, h, mut pixels) = bar.list(1080).unwrap();
            pixels.chunks_exact_mut(4).for_each(|p| p.swap(0, 2));
            image::RgbaImage::from_raw(w as u32, h as u32, pixels).unwrap().save(Path::new(&folder).join(format!("bar-{scale}.png"))).unwrap();
        }
    }
    unsafe { SetWindowLongPtrW(bar.window, GWLP_USERDATA, 0) };
    unsafe { DestroyWindow(bar.window) };
}
/// Opens the real bar with the shortcut path and picks with a click and a key:
/// `cargo test -- --ignored side_bar_on_screen`.
#[test]
#[ignore = "Shows the side bar on the screen for a moment"]
fn side_bar_on_screen() {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::GetCapture;
    let (tx, rx) = mpsc::channel();
    let app = AppHandle { tx, ..headless::mock().a };
    let settings = Settings { on: true, tools: ["ocr", "watch", "mixer"].map(str::to_owned).to_vec(), at: None };
    SHARED.lock().unwrap().settings = Some(settings.clone());
    let mut bar = Bar::create(&app, settings, true).unwrap();
    let wait = |ms| {
        let until = Instant::now() + Duration::from_millis(ms);
        let mut msg = MSG::default();
        while Instant::now() < until {
            while unsafe { PeekMessageW(&mut msg, null_mut(), 0, 0, PM_REMOVE) } != 0 {
                unsafe { DispatchMessageW(&msg) };
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    };
    let opened = || rx.try_iter().filter(|(id, _)| *id == "open-tool").map(|(_, v)| v).collect::<Vec<_>>();
    bar.draw();
    wait(900);
    bar.show(true);
    wait(1100);
    let (x, y) = (bar.px(PAD + SQUARE + GAP + 20), bar.px(PAD + 20));
    let place = ((y << 16) | x) as isize;
    let send = |bar: &Bar, msg, w| unsafe { SendMessageW(bar.window, msg, w, place) };
    // The second half of a double click on the handle picks nothing.
    send(&bar, WM_LBUTTONDBLCLK, 0);
    send(&bar, WM_LBUTTONUP, 0);
    assert!(bar.open && opened().is_empty());
    send(&bar, WM_LBUTTONDOWN, 0);
    send(&bar, WM_LBUTTONUP, 0);
    assert!(!bar.open);
    assert_eq!(opened(), [json!("watch")]);
    bar.show(true);
    unsafe { SendMessageW(bar.window, WM_KEYDOWN, 0x33, 0) };
    assert_eq!(opened(), [json!("mixer")]);
    bar.show(true);
    unsafe { SendMessageW(bar.window, WM_KEYDOWN, VK_ESCAPE as usize, 0) };
    assert!(!bar.open && opened().is_empty());
    // Escape gives the focus back.
    let own = unsafe { CreateWindowExW(0, windows_sys::w!("STATIC"), null(), WS_POPUP | WS_VISIBLE, 0, 0, 9, 9, null_mut(), null_mut(), null_mut(), null()) };
    unsafe { SetForegroundWindow(own) };
    if unsafe { GetForegroundWindow() } == own {
        bar.show(true);
        assert_eq!(unsafe { GetForegroundWindow() }, bar.window);
        send(&bar, WM_KEYDOWN, VK_ESCAPE as usize);
        assert_eq!(unsafe { GetForegroundWindow() }, own);
        // Another window coming to the front closes the list and stays there.
        bar.show(true);
        unsafe { SetForegroundWindow(own) };
        assert!(!bar.open);
        assert_eq!(unsafe { GetForegroundWindow() }, own);
    } else {
        println!("Windows refused the focus, that part was skipped");
    }
    unsafe { DestroyWindow(own) };
    // The shortcut during a drag opens the list at the edge and lets the mouse go.
    unsafe { SetCapture(bar.window) };
    (bar.from, bar.moved) = (Some(Default::default()), true);
    bar.show(true);
    assert!(bar.from.is_none() && unsafe { GetCapture() }.is_null());
    bar.show(false);
    // A drag that is cut short leaves no handle in the middle of the screen.
    let place = |bar: &Bar| {
        let mut r = RECT::default();
        unsafe { GetWindowRect(bar.window, &mut r) };
        (r.left, r.top)
    };
    let home = place(&bar);
    unsafe { SetCapture(bar.window) };
    (bar.from, bar.moved) = (Some(Default::default()), true);
    unsafe { SetWindowPos(bar.window, null_mut(), 400, 400, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE) };
    bar.draw();
    assert_eq!(place(&bar), (400, 400));
    unsafe { ReleaseCapture() };
    assert_eq!(place(&bar), home);
    unsafe { SetWindowLongPtrW(bar.window, GWLP_USERDATA, 0) };
    unsafe { DestroyWindow(bar.window) };
}
/// Prints the time to redraw the open list and checks that this keeps no GDI
/// objects: `cargo test -- --ignored --nocapture side_bar_cost`.
#[test]
#[ignore = "Shows the side bar on the screen for a moment"]
fn side_bar_cost() {
    use windows_sys::Win32::System::Threading::{GR_GDIOBJECTS, GetCurrentProcess, GetGuiResources};
    let app = headless::mock().a;
    let objects = || unsafe { GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS) };
    for count in [5, 40] {
        let tools = catalog(true).iter().take(count).map(|v| v["id"].as_str().unwrap().to_owned()).collect();
        let mut bar = Bar::create(&app, Settings { on: true, tools, at: None }, true).unwrap();
        bar.open = true;
        bar.draw();
        let (before, start) = (objects(), Instant::now());
        for i in 0..40 {
            bar.hover = Some(i % count);
            bar.draw();
        }
        println!("{count} tools: {:.2} ms per hover", start.elapsed().as_secs_f64() * 1000. / 40.);
        assert_eq!(objects(), before);
        unsafe { SetWindowLongPtrW(bar.window, GWLP_USERDATA, 0) };
        unsafe { DestroyWindow(bar.window) };
    }
}
/// Runs the real thread of the bar and prints its processor time while nothing
/// happens: `cargo test -- --ignored --nocapture side_bar_idle`.
#[test]
#[ignore = "Shows the side bar on the screen for some seconds"]
fn side_bar_idle() {
    use windows_sys::Win32::{Foundation::FILETIME, System::Threading::{GetCurrentThread, GetThreadTimes}};
    let app = headless::mock().a;
    let quit = app.quit.clone();
    SHARED.lock().unwrap().settings = Some(Settings { on: true, ..Default::default() });
    let bar = std::thread::spawn(move || {
        run(app, false);
        let mut t = [FILETIME::default(); 4];
        let [a, b, kernel, user] = &mut t;
        unsafe { GetThreadTimes(GetCurrentThread(), a, b, kernel, user) };
        (t[2].dwLowDateTime + t[3].dwLowDateTime) as f64 / 10_000.
    });
    std::thread::sleep(Duration::from_millis(500));
    let thread = SHARED.lock().unwrap().thread;
    let window = unsafe { FindWindowW(windows_sys::w!("QUANTSideBar"), null()) };
    let width = || {
        let mut r = RECT::default();
        unsafe { GetWindowRect(window, &mut r) };
        r.right - r.left
    };
    let handle = width();
    for open in [true, false] {
        unsafe { PostThreadMessageW(thread, TOGGLE, 0, 0) };
        std::thread::sleep(Duration::from_millis(700));
        assert_eq!(width() > handle, open);
    }
    std::thread::sleep(Duration::from_secs(9));
    quit.store(true, SeqCst);
    unsafe { PostThreadMessageW(thread, WM_NULL, 0, 0) };
    println!("{} ms of processor time in 11 seconds, with opening once", bar.join().unwrap());
}
