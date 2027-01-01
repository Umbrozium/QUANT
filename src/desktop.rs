//! Tools on the Windows desktop: shortcut icons and small widgets.
//!
//! An icon is a normal shortcut that starts `QUANT.exe --tool <id>`. A widget is
//! a window of QUANT that belongs to the desktop, below all other windows.
use super::*;
use layout::tr;
use std::{
    collections::BTreeMap,
    ptr::{null, null_mut},
};
use windows_sys::Win32::{
    Foundation::{HWND, LPARAM, SIZE},
    Graphics::Gdi::*,
    System::{
        DataExchange::COPYDATASTRUCT,
        LibraryLoader::GetModuleHandleW,
        Threading::GetCurrentThreadId,
    },
    UI::{
        HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI},
        Input::KeyboardAndMouse::{GetAsyncKeyState, ReleaseCapture, SetCapture, VK_LBUTTON, VK_RBUTTON},
    },
};

/// Tells our own message from messages of other programs.
const OPEN: usize = 0x5155_414e;
/// Size of a widget and its icon at 100 % scale.
pub const TILE: (i32, i32) = (96, 94);

/// A tool that a second launch asked for.
static ASKED: Mutex<Option<String>> = Mutex::new(None);
/// Position of each widget on the screen, in pixels.
pub type Places = BTreeMap<String, [i32; 2]>;
/// The widgets keep their own settings file. The main window draws nothing while
/// it is hidden in the tray, so it could not save a change for them.
struct Wanted {
    /// Read from the file before the first use.
    places: Option<Places>,
    en: bool,
    /// Thread of the widgets, 0 before the first one.
    thread: u32,
}
static WANTED: Mutex<Wanted> = Mutex::new(Wanted { places: None, en: false, thread: 0 });
const SETTINGS: &str = "widgets";

impl Wanted {
    fn places(&mut self) -> &mut Places {
        self.places.get_or_insert_with(|| {
            let file = fs::read(dir().join(format!("{SETTINGS}.json")));
            file.ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default()
        })
    }
}
/// Moves, adds or (without a position) removes a widget and saves that.
fn put(app: &AppHandle, id: &str, at: Option<[i32; 2]>) -> Result<()> {
    let mut wanted = WANTED.lock().unwrap();
    let places = wanted.places();
    match at {
        Some(at) => places.insert(id.into(), at),
        None => places.remove(id),
    };
    let saved = if app.hwnd == 0 { Ok(()) } else { write(SETTINGS, places) };
    refresh(app, &mut wanted);
    saved
}
/// Wakes the thread of the widgets, or starts it for the first one.
fn refresh(app: &AppHandle, wanted: &mut Wanted) {
    if app.hwnd == 0 {
        return;
    }
    if wanted.thread != 0 {
        unsafe { PostThreadMessageW(wanted.thread, WM_NULL, 0, 0) };
    } else if !wanted.places().is_empty() && !STARTED.swap(true, SeqCst) {
        let app = app.clone();
        std::thread::spawn(move || run(app));
    }
}
static STARTED: AtomicBool = AtomicBool::new(false);

/// The tool after `--tool` on the command line.
pub fn requested() -> Option<String> {
    let mut args = std::env::args();
    args.find(|a| a == "--tool")?;
    args.next()
}
/// Passes the tool to the QUANT that already runs.
pub fn hand_over(window: HWND, id: &str) {
    let data = COPYDATASTRUCT { dwData: OPEN, cbData: id.len() as u32, lpData: id.as_ptr() as _ };
    unsafe {
        SendMessageTimeoutW(window, WM_COPYDATA, 0, &data as *const _ as LPARAM, SMTO_ABORTIFHUNG, 2000, null_mut());
    }
}
/// Reads the message from `hand_over`. False for messages of other programs.
///
/// # Safety
/// `l` must be the parameter of a WM_COPYDATA message.
pub unsafe fn received(l: LPARAM) -> bool {
    let data = unsafe { &*(l as *const COPYDATASTRUCT) };
    if data.dwData != OPEN || data.lpData.is_null() || data.cbData > 64 {
        return false;
    }
    let bytes = unsafe { std::slice::from_raw_parts(data.lpData.cast::<u8>(), data.cbData as usize) };
    *ASKED.lock().unwrap() = std::str::from_utf8(bytes).ok().map(str::to_owned);
    true
}

pub fn drawing(id: &str) -> Option<String> {
    static ICONS: std::sync::OnceLock<HashMap<String, String>> = std::sync::OnceLock::new();
    ICONS
        .get_or_init(|| serde_json::from_str(include_str!("../ui/icons.json")).unwrap())
        .get(id)
        .cloned()
}
/// The dark rounded tile with the drawing of a tool. `inner` is the space for the drawing.
pub fn picture(id: &str, (w, h): (u32, u32), scale: f32, inner: (f32, f32, f32), opacity: f32) -> Option<resvg::tiny_skia::Pixmap> {
    let (width, height) = (w as f32 / scale, h as f32 / scale);
    let (x, y, size) = inner;
    let radius = width * 0.2;
    let xml = format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}"><rect x=".5" y=".5" width="{}" height="{}" rx="{radius}" fill="#151518" fill-opacity="{opacity}" stroke="#fff" stroke-opacity=".12"/><g transform="translate({x} {y}) scale({})" color="#62ebac" fill="none" stroke="#fff" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round">{}</g></svg>"##,
        width - 1.,
        height - 1.,
        size / 24.,
        drawing(id)?.replace("currentColor", "#fff"),
    );
    let tree = resvg::usvg::Tree::from_str(&xml, &Default::default()).ok()?;
    let mut map = resvg::tiny_skia::Pixmap::new(w, h)?;
    resvg::render(&tree, resvg::tiny_skia::Transform::from_scale(scale, scale), &mut map.as_mut());
    Some(map)
}
/// A Windows icon with all common sizes, each stored as PNG.
fn icon(id: &str) -> Option<Vec<u8>> {
    let sizes = [16u32, 24, 32, 48, 64, 256];
    let mut head = vec![0, 0, 1, 0, sizes.len() as u8, 0];
    let mut body = Vec::new();
    for size in sizes {
        let map = picture(id, (size, size), size as f32 / 48., (10., 10., 28.), 1.)?;
        let pixels = map.pixels().iter().flat_map(|p| {
            let c = p.demultiply();
            [c.red(), c.green(), c.blue(), c.alpha()]
        });
        let image = image::RgbaImage::from_raw(size, size, pixels.collect())?;
        let mut png = std::io::Cursor::new(Vec::new());
        image.write_to(&mut png, image::ImageFormat::Png).ok()?;
        let png = png.into_inner();
        let start = 6 + 16 * sizes.len() + body.len();
        // 0 stands for 256.
        head.extend([size as u8, size as u8, 0, 0, 1, 0, 32, 0]);
        head.extend((png.len() as u32).to_le_bytes());
        head.extend((start as u32).to_le_bytes());
        body.extend(png);
    }
    head.extend(body);
    Some(head)
}
fn file_name(title: &str) -> String {
    let clean: String = title.chars().map(|c| if r#"<>:"/\|?*"#.contains(c) { '-' } else { c }).collect();
    format!("{}.lnk", clean.trim())
}
/// Puts a shortcut for the tool into the folder and returns the file.
fn shortcut(folder: &Path, icons: &Path, id: &str, title: &str) -> Result<PathBuf> {
    use windows::{
        Win32::{System::Com::*, UI::Shell::*},
        core::{HSTRING, Interface},
    };
    fs::create_dir_all(icons).map_err(err)?;
    let picture = icons.join(format!("{id}.ico"));
    fs::write(&picture, icon(id).ok_or("icon")?).map_err(err)?;
    let link = folder.join(file_name(title));
    let (exe, id, title, target) = (std::env::current_exe().map_err(err)?, id.to_owned(), title.to_owned(), link.clone());
    // The shell wants its own thread, like in system.rs.
    std::thread::spawn(move || unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let result = (|| -> windows::core::Result<()> {
            let shell: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
            shell.SetPath(&HSTRING::from(exe.as_path()))?;
            shell.SetArguments(&HSTRING::from(format!("--tool {id}")))?;
            if let Some(folder) = exe.parent() {
                shell.SetWorkingDirectory(&HSTRING::from(folder))?;
            }
            shell.SetDescription(&HSTRING::from(format!("QUANT · {title}")))?;
            shell.SetIconLocation(&HSTRING::from(picture.as_path()), 0)?;
            shell.cast::<IPersistFile>()?.Save(&HSTRING::from(target.as_path()), true)
        })();
        CoUninitialize();
        result
    })
    .join()
    .map_err(|_| "shell")?
    .map_err(err)?;
    Ok(link)
}

/// Draws a widget: the tile, the icon and the name. Colours are premultiplied BGRA.
pub fn tile(id: &str, title: &str, scale: f32, opacity: f32) -> Option<(i32, i32, Vec<u8>)> {
    let (w, h) = ((TILE.0 as f32 * scale) as i32, (TILE.1 as f32 * scale) as i32);
    let map = picture(id, (w as u32, h as u32), scale, (33., 12., 30.), opacity)?;
    let mut out: Vec<u8> = map.data().chunks_exact(4).flat_map(|p| [p[2], p[1], p[0], p[3]]).collect();
    let side = (5. * scale) as i32;
    let area = RECT { left: side, top: (48. * scale) as i32, right: w - side, bottom: h - side };
    write_on(&mut out, (w, h), area, title, 11. * scale, DT_WORDBREAK)?;
    Some((w, h, out))
}
/// Writes white text in the middle of an area of a premultiplied BGRA picture.
pub fn write_on(out: &mut [u8], (w, h): (i32, i32), mut area: RECT, text: &str, size: f32, flags: u32) -> Option<()> {
    unsafe {
        // GDI has no transparency. White text on black gives the coverage instead.
        let dc = CreateCompatibleDC(null_mut());
        let mut bits = null_mut();
        let bitmap = shot::dib(dc, w, h, &mut bits);
        if bitmap.is_null() {
            DeleteDC(dc);
            return None;
        }
        let old = SelectObject(dc, bitmap);
        let font = CreateFontW(
            -size as i32, 0, 0, 0, FW_SEMIBOLD as _, 0, 0, 0,
            DEFAULT_CHARSET as _, 0, 0, ANTIALIASED_QUALITY as _, 0, windows_sys::w!("Segoe UI"),
        );
        let plain = SelectObject(dc, font);
        SetBkMode(dc, TRANSPARENT as _);
        SetTextColor(dc, 0xffffff);
        let top = area.top;
        let mut text = wide(text);
        let flags = flags | DT_CENTER | DT_NOPREFIX | DT_END_ELLIPSIS;
        let mut needed = area;
        let height = DrawTextW(dc, text.as_mut_ptr(), -1, &mut needed, flags | DT_CALCRECT);
        area.top += ((area.bottom - top - height) / 2).max(0);
        DrawTextW(dc, text.as_mut_ptr(), -1, &mut area, flags);
        GdiFlush();
        let mask = std::slice::from_raw_parts(bits.cast::<u8>(), out.len());
        for (p, m) in out.chunks_exact_mut(4).zip(mask.chunks_exact(4)) {
            let cover = u32::from(m[1]);
            for v in p {
                *v = (cover + u32::from(*v) * (255 - cover) / 255) as u8;
            }
        }
        SelectObject(dc, plain);
        SelectObject(dc, old);
        DeleteObject(font);
        DeleteObject(bitmap);
        DeleteDC(dc);
    }
    Some(())
}
pub fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}
/// The last window behind everything. Its children survive "Show desktop".
fn program_manager() -> HWND {
    unsafe { FindWindowW(windows_sys::w!("Progman"), null()) }
}

/// Shows an image with transparency as the whole window.
pub fn paint(window: HWND, w: i32, h: i32, pixels: &[u8], at: Option<POINT>) {
    unsafe {
        let dc = CreateCompatibleDC(null_mut());
        let mut bits = null_mut();
        let bitmap = shot::dib(dc, w, h, &mut bits);
        if !bitmap.is_null() {
            std::ptr::copy_nonoverlapping(pixels.as_ptr(), bits.cast(), pixels.len());
            let old = SelectObject(dc, bitmap);
            let blend = BLENDFUNCTION {
                BlendOp: AC_SRC_OVER as u8, BlendFlags: 0, SourceConstantAlpha: 255, AlphaFormat: AC_SRC_ALPHA as u8,
            };
            let (size, start) = (SIZE { cx: w, cy: h }, POINT { x: 0, y: 0 });
            let at = at.as_ref().map_or(null(), |p| p as *const POINT);
            UpdateLayeredWindow(window, null_mut(), at, &size, dc, &start, 0, &blend, ULW_ALPHA);
            SelectObject(dc, old);
            DeleteObject(bitmap);
        }
        DeleteDC(dc);
    }
}
/// Keeps a window out of recordings and screenshots, then makes it transparent for
/// `paint`. Windows refuses the first step once a window is layered.
pub fn hide_and_layer(window: HWND) -> bool {
    unsafe {
        let hidden = SetWindowDisplayAffinity(window, WDA_EXCLUDEFROMCAPTURE) != 0;
        SetWindowLongPtrW(window, GWL_EXSTYLE, GetWindowLongPtrW(window, GWL_EXSTYLE) | WS_EX_LAYERED as isize);
        hidden
    }
}
/// Recording, clips and screenshots act at once. Other tools open.
pub fn act(app: &AppHandle, id: &str) {
    let action = match id {
        "capture" => "record",
        "clipping" => "clip",
        "screenshot" => return shot::start(app, shot::Mode::Pick, false),
        _ => return open(app, id),
    };
    let app = app.clone();
    std::thread::spawn(move || {
        if let Err(e) = capture::dispatch(&app, action) {
            let _ = app.emit("capture-warning", e);
            app.visible(true);
        }
    });
}
fn open(app: &AppHandle, id: &str) {
    let _ = app.emit("open-tool", id);
    app.visible(true);
}
/// Shows a menu at the mouse. Returns the number of the chosen line, from 1.
pub fn popup_menu(window: HWND, labels: &[&[u16]]) -> i32 {
    unsafe {
        let menu = CreatePopupMenu();
        for (i, label) in labels.iter().enumerate() {
            AppendMenuW(menu, MF_STRING, i + 1, label.as_ptr());
        }
        let mut at = POINT::default();
        GetCursorPos(&mut at);
        // Without this the menu stays open after a click elsewhere.
        SetForegroundWindow(window);
        let key = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, at.x, at.y, 0, window, null());
        DestroyMenu(menu);
        key
    }
}
/// Scale of the display at this point. Displays may differ, and it may change at any time.
pub fn scale_at(at: POINT) -> f32 {
    let (mut x, mut y) = (96, 96);
    unsafe { GetDpiForMonitor(MonitorFromPoint(at, MONITOR_DEFAULTTONEAREST), MDT_EFFECTIVE_DPI, &mut x, &mut y) };
    x as f32 / 96.
}
/// The main display. Windows lists the displays in any order.
pub fn main_display(screens: &[RECT]) -> RECT {
    screens.iter().find(|r| r.left == 0 && r.top == 0).or(screens.first()).copied().unwrap_or_default()
}

struct Widget {
    window: HWND,
    id: String,
    app: AppHandle,
    en: bool,
    /// Mouse and window position when the button went down.
    from: Option<(POINT, POINT)>,
    moved: bool,
    hover: bool,
}
impl Widget {
    fn create(app: &AppHandle, id: &str, at: [i32; 2], en: bool) -> Option<Box<Self>> {
        unsafe {
            let class = WNDCLASSW {
                lpfnWndProc: Some(widget_proc),
                hInstance: GetModuleHandleW(null()),
                hCursor: LoadCursorW(null_mut(), IDC_HAND),
                lpszClassName: windows_sys::w!("QUANTWidget"),
                ..Default::default()
            };
            RegisterClassW(&class);
            let window = CreateWindowExW(
                WS_EX_TOOLWINDOW | WS_EX_LAYERED | WS_EX_NOACTIVATE,
                class.lpszClassName, null(), WS_POPUP, at[0], at[1], 0, 0,
                program_manager(), null_mut(), class.hInstance, null(),
            );
            if window.is_null() {
                return None;
            }
            let mut widget = Box::new(Self {
                window, id: id.into(), app: app.clone(), en, from: None, moved: false, hover: false,
            });
            widget.draw();
            SetWindowLongPtrW(window, GWLP_USERDATA, &mut *widget as *mut Self as isize);
            ShowWindow(window, SW_SHOWNOACTIVATE);
            Some(widget)
        }
    }
    fn draw(&self) {
        let scale = scale_at(self.place());
        let items = catalog(self.en);
        let title = items.iter().find(|v| v["id"] == self.id.as_str()).and_then(|v| v["title"].as_str());
        let Some((w, h, pixels)) = tile(&self.id, title.unwrap_or_default(), scale, if self.hover { 0.97 } else { 0.78 }) else {
            return;
        };
        paint(self.window, w, h, &pixels, None);
    }
    fn place(&self) -> POINT {
        let mut r = RECT::default();
        unsafe { GetWindowRect(self.window, &mut r) };
        POINT { x: r.left, y: r.top }
    }
    fn put(&self, at: Option<[i32; 2]>) {
        if let Err(e) = put(&self.app, &self.id, at) {
            let _ = self.app.emit("capture-warning", e);
            self.app.visible(true);
        }
    }
    /// Back to its saved place, or onto another display while its own is gone.
    fn settle(&self) {
        let at = WANTED.lock().unwrap().places().get(&self.id).copied();
        if let Some([x, y]) = at.map(|at| visible(at, &monitors())) {
            unsafe { SetWindowPos(self.window, null_mut(), x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE) };
        }
        self.draw();
    }
}
unsafe extern "system" fn widget_proc(h: HWND, msg: u32, w: usize, l: isize) -> isize {
    unsafe {
        let data = GetWindowLongPtrW(h, GWLP_USERDATA) as *mut Widget;
        if data.is_null() {
            return DefWindowProcW(h, msg, w, l);
        }
        let widget = &mut *data;
        match msg {
            WM_MOUSEACTIVATE => return MA_NOACTIVATE as isize,
            // Clicks and other windows never lift a widget above programs.
            // A plain move keeps its order: sorting it again on every step flickers.
            WM_WINDOWPOSCHANGING => {
                let change = &mut *(l as *mut WINDOWPOS);
                if change.flags & SWP_NOZORDER == 0 {
                    change.hwndInsertAfter = HWND_BOTTOM;
                }
            }
            WM_LBUTTONDOWN => {
                let mut at = POINT::default();
                GetCursorPos(&mut at);
                widget.from = Some((at, widget.place()));
                widget.moved = false;
                SetCapture(h);
                return 0;
            }
            WM_MOUSEMOVE => {
                if !widget.hover {
                    widget.hover = true;
                    widget.draw();
                    SetTimer(h, 1, 120, None);
                }
                if let Some((from, start)) = widget.from {
                    let mut at = POINT::default();
                    GetCursorPos(&mut at);
                    let (x, y) = (at.x - from.x, at.y - from.y);
                    widget.moved |= x.abs().max(y.abs()) > 4;
                    if widget.moved {
                        SetWindowPos(h, null_mut(), start.x + x, start.y + y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
                    }
                }
                return 0;
            }
            // The mouse left when it is over another window.
            WM_TIMER => {
                let mut at = POINT::default();
                GetCursorPos(&mut at);
                if widget.from.is_none() && WindowFromPoint(at) != h {
                    KillTimer(h, 1);
                    widget.hover = false;
                    widget.draw();
                }
                return 0;
            }
            WM_LBUTTONUP if widget.from.take().is_some() => {
                ReleaseCapture();
                if widget.moved {
                    let at = widget.place();
                    widget.put(Some([at.x, at.y]));
                } else {
                    act(&widget.app, &widget.id);
                }
                return 0;
            }
            // Another window took the mouse during a drag. The widget stays where it is now.
            WM_CAPTURECHANGED => {
                if widget.from.take().is_some() && widget.moved {
                    let at = widget.place();
                    widget.put(Some([at.x, at.y]));
                }
            }
            WM_RBUTTONUP => {
                let labels = [tr(widget.en, "Otevřít", "Open"), tr(widget.en, "Odebrat z plochy", "Remove from desktop")].map(wide);
                // The menu handles other messages of this window, so nothing is borrowed meanwhile.
                let chosen = popup_menu(h, &[&labels[0], &labels[1]]);
                let widget = &*data;
                match chosen {
                    1 => open(&widget.app, &widget.id),
                    2 => widget.put(None),
                    _ => {}
                }
                return 0;
            }
            WM_DISPLAYCHANGE => widget.settle(),
            WM_DPICHANGED => {
                widget.draw();
                return 0;
            }
            _ => {}
        }
        DefWindowProcW(h, msg, w, l)
    }
}
/// Keeps the widgets on the screen the same as in the settings.
fn run(app: AppHandle) {
    unsafe {
        // Makes the message queue, then other threads may wake this one.
        let mut msg = MSG::default();
        PeekMessageW(&mut msg, null_mut(), 0, 0, PM_NOREMOVE);
        WANTED.lock().unwrap().thread = GetCurrentThreadId();
        // Explorer destroys the widgets when it restarts. This brings them back.
        SetTimer(null_mut(), 0, 3000, None);
        let mut list: Vec<Box<Widget>> = Vec::new();
        'widgets: while !app.quit.load(SeqCst) {
            let (places, en) = {
                let mut wanted = WANTED.lock().unwrap();
                (wanted.places().clone(), wanted.en)
            };
            // A widget made while Explorer was still starting has no owner and would
            // vanish with "Show desktop", so it is made again once the desktop is there.
            let desktop = program_manager();
            list.retain(|w| {
                let keep = places.contains_key(&w.id) && w.en == en && GetWindow(w.window, GW_OWNER) == desktop && IsWindow(w.window) != 0;
                if !keep {
                    SetWindowLongPtrW(w.window, GWLP_USERDATA, 0);
                    DestroyWindow(w.window);
                }
                keep
            });
            let screens = monitors();
            for (id, at) in &places {
                if !list.iter().any(|w| w.id == *id) {
                    list.extend(Widget::create(&app, id, visible(*at, &screens), en));
                }
            }
            // Changes arrive as messages without a window. Mouse moves need no new look.
            loop {
                if GetMessageW(&mut msg, null_mut(), 0, 0) <= 0 {
                    break 'widgets;
                }
                DispatchMessageW(&msg);
                if msg.hwnd.is_null() {
                    break;
                }
            }
        }
        for w in list {
            SetWindowLongPtrW(w.window, GWLP_USERDATA, 0);
            DestroyWindow(w.window);
        }
    }
}
/// A position on a display that is gone moves to the main one. The widgets keep
/// their places among each other, so they do not pile up in one spot.
fn visible(at: [i32; 2], screens: &[RECT]) -> [i32; 2] {
    let on = |r: &RECT| at[0] + 40 > r.left && at[0] + 40 < r.right && at[1] + 40 > r.top && at[1] + 40 < r.bottom;
    if screens.is_empty() || screens.iter().any(on) {
        return at;
    }
    let r = main_display(screens);
    let inside = |n: i32, start: i32, end: i32| start + (n - start).rem_euclid((end - start - 100).max(1));
    [inside(at[0], r.left, r.right), inside(at[1], r.top, r.bottom)]
}
/// The first free spot, one below the other along the right edge.
fn free_place(places: &Places, r: RECT, scale: f32) -> [i32; 2] {
    let px = |n: i32| (n as f32 * scale) as i32;
    let rows = ((r.bottom - r.top - px(80)) / px(130)).max(1);
    let spot = |i: i32| [r.right - px(140 + i / rows * 110), r.top + px(40 + i % rows * 130)];
    let free = |at: &[i32; 2]| {
        !places.values().any(|p| (p[0] - at[0]).abs() < px(TILE.0) && (p[1] - at[1]).abs() < px(TILE.1))
    };
    (0..100).map(spot).find(free).unwrap_or(spot(0))
}
pub fn configure(app: &AppHandle, en: bool) {
    let mut wanted = WANTED.lock().unwrap();
    wanted.en = en;
    refresh(app, &mut wanted);
}

/// A tool card that is being dragged out of the window.
#[derive(Default)]
pub struct Drag(Option<usize>);
impl App {
    pub fn open_requested(&mut self) {
        let asked = ASKED.lock().unwrap().take();
        if let Some(id) = asked {
            self.open_id(&id);
        }
    }
    pub fn open_id(&mut self, id: &str) {
        if let Some(i) = self.items.iter().position(|v| v["id"] == id) {
            self.open_tool(i);
        }
    }
    fn set_widget(&mut self, id: &str, at: Option<[i32; 2]>) {
        if let Err(e) = put(&self.a, id, at) {
            self.notice = record::message(self.p.en, &e);
        }
    }
    fn title(&self, i: usize) -> String {
        self.items[i]["title"].as_str().unwrap_or_default().into()
    }
    fn add_icon(&mut self, i: usize) {
        let id = self.items[i]["id"].as_str().unwrap_or_default();
        match shortcut(&user_folder(true), &dir().join("icons"), id, &self.title(i)) {
            Ok(_) => self.success(tr(self.p.en, "Ikona je na ploše", "Icon added to the desktop")),
            Err(e) => self.notice = record::message(self.p.en, &e),
        }
    }
    fn add_widget(&mut self, i: usize, at: Option<POINT>) {
        let id = self.items[i]["id"].as_str().unwrap_or_default().to_owned();
        let at = at.map_or_else(
            || {
                let r = main_display(&monitors());
                let scale = scale_at(POINT { x: r.left, y: r.top });
                free_place(WANTED.lock().unwrap().places(), r, scale)
            },
            |p| {
                let half = |n: i32| (n as f32 * scale_at(p) / 2.) as i32;
                [p.x - half(TILE.0), p.y - half(TILE.1)]
            },
        );
        self.set_widget(&id, Some(at));
        // Without QUANT there is no widget after a restart.
        if !self.auto && self.a.hwnd != 0 {
            self.auto = true;
            self.save_startup();
            if self.notice.is_empty() {
                self.notice = tr(
                    self.p.en,
                    "QUANT se teď spouští s Windows, aby widget zůstal i po restartu. Změníš to v Nastavení.",
                    "QUANT now starts with Windows, so the widget is there after a restart. Change it in Settings.",
                )
                .into();
            }
        }
    }
    pub fn desktop_menu(&mut self, ui: &mut Ui, i: usize) {
        let en = self.p.en;
        let id = self.items[i]["id"].as_str().unwrap_or_default().to_owned();
        if ui.button(tr(en, "Ikona na plochu", "Add desktop icon")).clicked() {
            self.add_icon(i);
            ui.close_menu();
        }
        // from sidebar.rs: the bar on the edge of the screen
        let listed = sidebar::has(&id);
        let label = if listed {
            tr(en, "Odebrat z postranní lišty", "Remove from side bar")
        } else {
            tr(en, "Přidat do postranní lišty", "Add to side bar")
        };
        if ui.button(label).clicked() {
            if let Err(e) = sidebar::set(&self.a, &id, !listed) {
                self.notice = record::message(en, &e);
            }
            ui.close_menu();
        }
        let shown = WANTED.lock().unwrap().places().contains_key(&id);
        let label = if shown {
            tr(en, "Odebrat widget z plochy", "Remove desktop widget")
        } else {
            tr(en, "Widget na plochu", "Add desktop widget")
        };
        if ui.button(label).clicked() {
            if shown {
                self.set_widget(&id, None);
            } else {
                self.add_widget(i, None);
            }
            ui.close_menu();
        }
    }
    /// Remembers a pressed card. The mouse may leave the window with it.
    pub fn hold_card(&mut self, i: usize) {
        self.drag = Drag(Some(i));
    }
    /// A card that is released over the desktop becomes a widget there.
    pub fn drop_card(&mut self, ctx: &Context) {
        let Some(i) = self.drag.0 else { return };
        ctx.request_repaint_after(Duration::from_millis(30));
        // Windows reports the physical button, which is the right one for left-handed users.
        let main = if unsafe { GetSystemMetrics(SM_SWAPBUTTON) } != 0 { VK_RBUTTON } else { VK_LBUTTON };
        if self.a.hwnd == 0 || unsafe { GetAsyncKeyState(main as i32) } < 0 {
            return;
        }
        self.drag = Drag(None);
        let mut at = POINT::default();
        let mut name = [0u16; 64];
        unsafe {
            GetCursorPos(&mut at);
            GetClassNameW(WindowFromPoint(at), name.as_mut_ptr(), 64);
        }
        if on_desktop(&String::from_utf16_lossy(&name)) {
            self.add_widget(i, Some(at));
        }
    }
}
fn on_desktop(class: &str) -> bool {
    matches!(class.trim_end_matches('\0'), "Progman" | "WorkerW" | "SHELLDLL_DefView" | "SysListView32")
}

#[test]
fn shortcut_opens_the_tool() {
    use windows::{Win32::{System::Com::*, UI::Shell::*}, core::{HSTRING, Interface}};
    let dir = tempfile::tempdir().unwrap();
    let link = shortcut(dir.path(), &dir.path().join("icons"), "screenshot", "Audio/Video: č?").unwrap();
    assert_eq!(link.file_name().unwrap(), "Audio-Video- č-.lnk");
    let picture = fs::read(dir.path().join("icons/screenshot.ico")).unwrap();
    assert_eq!(&picture[..6], [0, 0, 1, 0, 6, 0]);
    std::thread::spawn(move || unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).unwrap();
        let shell: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER).unwrap();
        shell.cast::<IPersistFile>().unwrap().Load(&HSTRING::from(link.as_path()), STGM_READ).unwrap();
        let mut text = [0u16; 260];
        shell.GetArguments(&mut text).unwrap();
        assert!(String::from_utf16_lossy(&text).starts_with("--tool screenshot\0"));
    })
    .join()
    .unwrap();
}
#[test]
fn every_tool_has_a_picture() {
    for item in catalog(true) {
        let id = item["id"].as_str().unwrap();
        let (w, h, mut pixels) = tile(id, item["title"].as_str().unwrap(), 1.5, 0.8).expect(id);
        if let Some(folder) = std::env::var_os("QUANT_TILES") {
            pixels.chunks_exact_mut(4).for_each(|p| p.swap(0, 2));
            let image = image::RgbaImage::from_raw(w as u32, h as u32, pixels).unwrap();
            image.save(PathBuf::from(folder).join(format!("{id}.png"))).unwrap();
        }
    }
}
#[test]
fn widgets_stay_apart() {
    let r = |left, right| RECT { left, top: 0, right, bottom: 1080 };
    let main = r(0, 1920);
    // The second display is unplugged. Its widgets move over without piling up.
    let gone = [[1980, 60], [2084, 60], [2084, 190]];
    assert_eq!(gone.map(|at| visible(at, &[r(1920, 3840), main])), gone);
    let moved = gone.map(|at| visible(at, &[r(-1920, 0), main]));
    for (i, a) in moved.iter().enumerate() {
        assert!(a[0] >= 0 && a[0] < 1840 && a[1] >= 0 && a[1] < 1000, "{a:?}");
        assert!(moved[..i].iter().all(|b| (a[0] - b[0]).abs() >= 96 || (a[1] - b[1]).abs() >= 94), "{moved:?}");
    }
    // New widgets do not cover each other or leave the display, also at 200 %.
    for scale in [1., 1.5, 2.] {
        let (w, h) = ((96. * scale) as i32, (94. * scale) as i32);
        let mut places = Places::new();
        for i in 0..12 {
            let at = free_place(&places, main, scale);
            assert!(at[0] >= 0 && at[0] + w <= 1920 && at[1] >= 0 && at[1] + h <= 1080, "{scale} {i} {at:?}");
            assert!(places.values().all(|b| (at[0] - b[0]).abs() >= w || (at[1] - b[1]).abs() >= h), "{scale} {i} {at:?}");
            places.insert(i.to_string(), at);
        }
    }
}
#[test]
fn only_our_messages_open_tools() {
    let id = "ocr";
    let mut data = COPYDATASTRUCT { dwData: 1, cbData: 3, lpData: id.as_ptr() as _ };
    assert!(!unsafe { received(&data as *const _ as LPARAM) });
    data.dwData = OPEN;
    assert!(unsafe { received(&data as *const _ as LPARAM) });
    assert_eq!(ASKED.lock().unwrap().take().as_deref(), Some("ocr"));
}
/// Shows widgets on the real desktop: `QUANT_WIDGETS=5 cargo test -- --ignored widgets_on_desktop`.
#[test]
#[ignore]
fn widgets_on_desktop() {
    let Some(seconds) = std::env::var("QUANT_WIDGETS").ok().and_then(|v| v.parse().ok()) else { return };
    let app = headless::mock().a;
    let mut list: Vec<_> = ["capture", "clipping", "ytvideo", "convert", "screenshot"].iter().enumerate()
        .map(|(i, id)| Widget::create(&app, id, [60 + 104 * i as i32, 60], true).unwrap()).collect();
    list[1].hover = true;
    list[1].draw();
    let since = Instant::now();
    let mut msg = MSG::default();
    while since.elapsed() < Duration::from_secs(seconds) {
        while unsafe { PeekMessageW(&mut msg, null_mut(), 0, 0, PM_REMOVE) } != 0 {
            unsafe { DispatchMessageW(&msg) };
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    for w in &list {
        // Owned by the desktop, so always behind programs but above the wallpaper.
        assert_eq!(unsafe { GetWindow(w.window, GW_OWNER) }, program_manager());
        unsafe { SetWindowLongPtrW(w.window, GWLP_USERDATA, 0) };
        unsafe { DestroyWindow(w.window) };
    }
}
/// Picks "Remove" in the menu of a real widget and drags another one while the
/// screen is watched: `cargo test -- --ignored widget_menu_and_drag`.
#[test]
#[ignore = "Shows two widgets on the desktop for a moment"]
fn widget_menu_and_drag() {
    use windows_sys::Win32::{
        System::Threading::{GR_GDIOBJECTS, GetCurrentProcess, GetGuiResources},
        UI::Input::KeyboardAndMouse::{VK_DOWN, VK_RETURN},
    };
    let app = headless::mock().a;
    WANTED.lock().unwrap().places = Some([("ocr".to_owned(), [300, 300])].into());
    let mut widget = Widget::create(&app, "ocr", [300, 300], true).unwrap();
    unsafe {
        let (window, mut msg) = (widget.window as usize, MSG::default());
        let keys = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(400));
            for key in [VK_DOWN, VK_DOWN, VK_RETURN] {
                PostMessageW(window as _, WM_KEYDOWN, key as _, 0);
                std::thread::sleep(Duration::from_millis(60));
            }
        });
        SendMessageW(widget.window, WM_RBUTTONUP, 0, 0);
        keys.join().unwrap();
        assert!(WANTED.lock().unwrap().places().is_empty(), "the widget is still wanted");
        // A move must never lift, lower or repaint the widget.
        let below = |h| GetWindow(h, GW_HWNDNEXT);
        let order = below(widget.window);
        for i in 0..100 {
            SetWindowPos(widget.window, null_mut(), 300 + i * 3, 300, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
            while PeekMessageW(&mut msg, null_mut(), 0, 0, PM_REMOVE) != 0 {
                DispatchMessageW(&msg);
            }
            assert_eq!(below(widget.window), order, "step {i}");
        }
        // Another window takes the mouse during a drag: the new place counts.
        SetCapture(widget.window);
        (widget.from, widget.moved) = (Some(Default::default()), true);
        ReleaseCapture();
        assert_eq!(WANTED.lock().unwrap().places()["ocr"], [597, 300]);
        // Redrawing keeps no GDI objects.
        let objects = || GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS);
        widget.draw();
        let before = objects();
        (0..200).for_each(|_| widget.draw());
        assert_eq!(objects(), before);
        SetWindowLongPtrW(widget.window, GWLP_USERDATA, 0);
        DestroyWindow(widget.window);
    }
}
