//! Independent, non-interactive windows for recording time and translated captions.
use super::*;
use std::ptr::{null, null_mut};
use windows_sys::Win32::{
    Foundation::HWND, Graphics::Gdi::*, System::LibraryLoader::GetModuleHandleW,
};

/// Banner style of the stopwatch. The text size and both colours follow in the
/// upper bytes, as the window keeps only this one number.
const TIME: isize = 4;
fn time_style(look: &stopwatch::Look) -> isize {
    let [r, g, b] = look.text;
    let [br, bg, bb] = look.back;
    i64::from_le_bytes([TIME as u8, look.size, r, g, b, br, bg, bb]) as isize
}
pub fn elapsed(n: u64) -> String {
    format!("{:02}:{:02}:{:02}", n / 3600, n / 60 % 60, n % 60)
}
unsafe extern "system" fn draw(h: HWND, msg: u32, w: usize, l: isize) -> isize {
    unsafe {
        if msg != WM_PAINT {
            return DefWindowProcW(h, msg, w, l);
        }
        let mut ps = PAINTSTRUCT::default();
        let screen = BeginPaint(h, &mut ps);
        let mut r = RECT::default();
        GetClientRect(h, &mut r);
        // Drawn aside and copied at once, so fast changes do not flicker.
        let (w, height) = (r.right, r.bottom);
        let dc = CreateCompatibleDC(screen);
        let page = CreateCompatibleBitmap(screen, w, height);
        let empty = SelectObject(dc, page);
        let data = GetWindowLongPtrW(h, GWLP_USERDATA);
        let [_, size, red, green, blue, back @ ..] = (data as i64).to_le_bytes();
        let style = data & 0xff;
        let bg = CreateSolidBrush(match style {
            1 => 0x24205a,
            TIME => u32::from_le_bytes([back[0], back[1], back[2], 0]),
            _ => 0x191510,
        });
        FillRect(dc, &r, bg);
        DeleteObject(bg);
        let font = CreateFontW(
            match style {
                0 => -21,
                TIME => -i32::from(size),
                _ => -16,
            },
            0,
            0,
            0,
            FW_SEMIBOLD as _,
            0,
            0,
            0,
            DEFAULT_CHARSET as _,
            0,
            0,
            CLEARTYPE_QUALITY as _,
            0,
            windows_sys::w!("Segoe UI"),
        );
        let old = SelectObject(dc, font);
        SetBkMode(dc, TRANSPARENT as _);
        let ink = match style {
            2 => 0xaceb62,
            TIME => u32::from_le_bytes([red, green, blue, 0]),
            _ => 0xffffff,
        };
        SetTextColor(dc, ink);
        let mut label = [0u16; 2048];
        let n = GetWindowTextW(h, label.as_mut_ptr(), 2048);
        r.left += 10;
        r.right -= 10;
        r.top += 6;
        r.bottom -= 6;
        let flags = DT_NOPREFIX
            | DT_CENTER
            | if style == 0 {
                DT_WORDBREAK | DT_END_ELLIPSIS
            } else if style == TIME {
                0
            } else {
                DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS
            };
        DrawTextW(dc, label.as_ptr(), n, &mut r, flags);
        SelectObject(dc, old);
        DeleteObject(font);
        BitBlt(screen, 0, 0, w, height, dc, 0, 0, SRCCOPY);
        SelectObject(dc, empty);
        DeleteObject(page);
        DeleteDC(dc);
        EndPaint(h, &ps);
        0
    }
}
pub struct Banner {
    h: HWND,
    last: String,
    left: bool,
    alpha: u8,
    /// Column and row of the stopwatch, 0 to 2 each.
    place: [u8; 2],
}
impl Banner {
    pub fn new() -> Self {
        unsafe {
            let class = WNDCLASSW {
                lpfnWndProc: Some(draw),
                hInstance: GetModuleHandleW(null()),
                lpszClassName: windows_sys::w!("QUANTBanner"),
                ..Default::default()
            };
            RegisterClassW(&class);
            let h = CreateWindowExW(
                WS_EX_TOOLWINDOW
                    | WS_EX_TOPMOST
                    | WS_EX_LAYERED
                    | WS_EX_NOACTIVATE
                    | WS_EX_TRANSPARENT,
                class.lpszClassName,
                null(),
                WS_POPUP,
                0,
                0,
                0,
                0,
                null_mut(),
                null_mut(),
                class.hInstance,
                null(),
            );
            if !h.is_null() {
                SetLayeredWindowAttributes(h, 0, 232, LWA_ALPHA);
                SetWindowDisplayAffinity(h, WDA_EXCLUDEFROMCAPTURE);
            }
            Self {
                h,
                last: String::new(),
                left: false,
                alpha: 232,
                place: [1, 0],
            }
        }
    }
    /// `corner`: 0 top right, 1 top left, 2 bottom right, 3 bottom left.
    pub fn badge(&mut self, label: &str, style: isize, monitor: RECT, corner: usize, alpha: u8) {
        self.left = corner % 2 == 1;
        self.fade(alpha);
        self.show(label, style, monitor, corner < 2)
    }
    pub fn time(&mut self, label: &str, look: &stopwatch::Look, monitor: RECT) {
        self.place = look.place;
        self.fade((u32::from(look.opacity) * 255 / 100) as u8);
        self.show(label, time_style(look), monitor, true)
    }
    fn fade(&mut self, alpha: u8) {
        if self.alpha != alpha && !self.h.is_null() {
            self.alpha = alpha;
            unsafe { SetLayeredWindowAttributes(self.h, 0, alpha, LWA_ALPHA) };
        }
    }
    pub fn show(&mut self, label: &str, style: isize, monitor: RECT, at_top: bool) {
        if self.h.is_null() {
            return;
        }
        unsafe {
            let mut msg = MSG::default();
            while PeekMessageW(&mut msg, self.h, 0, 0, PM_REMOVE) != 0 {
                DispatchMessageW(&msg);
            }
            let signature = format!(
                "{style}:{at_top}:{}:{:?}:{}:{}:{label}",
                self.left, self.place, monitor.left, monitor.top
            );
            if self.last == signature {
                return;
            }
            self.last = signature;
            if label.is_empty() {
                ShowWindow(self.h, SW_HIDE);
                return;
            }
            let text: Vec<u16> = label.encode_utf16().chain([0]).collect();
            let w = (monitor.right - monitor.left - 32).clamp(
                120,
                match style {
                    0 => 800,
                    3 => 400,
                    _ => 186,
                },
            );
            let h = match style {
                0 => 92,
                _ => 36,
            };
            let x = if matches!(style, 0 | 3) {
                (monitor.left + monitor.right - w) / 2
            } else if self.left {
                monitor.left + 18
            } else {
                monitor.right - w - 18
            };
            let y = if at_top {
                monitor.top + if style == 0 { 62 } else { 16 }
            } else {
                monitor.bottom - h - 56
            };
            let (x, y, w, h) = if style & 0xff == TIME {
                time_place(label, i32::from(style.to_le_bytes()[1]), self.place, monitor)
            } else {
                (x, y, w, h)
            };
            SetWindowLongPtrW(self.h, GWLP_USERDATA, style);
            SetWindowTextW(self.h, text.as_ptr());
            SetWindowPos(
                self.h,
                HWND_TOPMOST,
                x,
                y,
                w,
                h,
                SWP_NOACTIVATE | SWP_SHOWWINDOW,
            );
            InvalidateRect(self.h, null(), 0);
            UpdateWindow(self.h);
        }
    }
}
/// Left, top, width and height of the stopwatch. All digits of the font are equally wide.
fn time_place(label: &str, size: i32, [column, row]: [u8; 2], m: RECT) -> (i32, i32, i32, i32) {
    let longest = label.lines().map(|l| l.chars().count()).max().unwrap_or(0) as i32;
    let w = (longest * size * 58 / 100 + 24).min(m.right - m.left);
    let h = label.lines().count() as i32 * size * 143 / 100 + 12;
    let along = |start: i32, end: i32, length: i32, step: u8, last: i32| match step {
        0 => start + 18,
        1 => (start + end - length) / 2,
        _ => end - length - last,
    };
    // The lower row stays above the taskbar.
    (along(m.left, m.right, w, column, 18), along(m.top, m.bottom, h, row, 56), w, h)
}
impl Drop for Banner {
    fn drop(&mut self) {
        if !self.h.is_null() {
            unsafe {
                DestroyWindow(self.h);
            }
        }
    }
}
/// Recording badge, clip badge, English, monitor, corner and opacity.
pub type Badge = (bool, bool, bool, u32, usize, u8);
pub fn watch(app: AppHandle, settings: Arc<Mutex<Badge>>) {
    std::thread::spawn(move || {
        let mut badge = None;
        while !app.quit.load(SeqCst) {
            let v = app.hub.view();
            let (rec, clips, en, monitor, corner, alpha) = *settings.lock().unwrap();
            let label = if rec && v.recording {
                format!("REC   {}", elapsed(v.elapsed))
            } else if clips && v.replay {
                format!("{}   {} s", layout::tr(en, "KLIPY", "CLIPS"), v.buffered)
            } else {
                String::new()
            };
            if label.is_empty() {
                badge = None
            } else {
                let screens = monitors();
                if let Some(&screen) = screens.get(monitor as usize).or_else(|| screens.first()) {
                    badge.get_or_insert_with(Banner::new).badge(
                        &label,
                        if v.recording && rec { 1 } else { 2 },
                        screen,
                        corner,
                        alpha,
                    );
                }
            }
            std::thread::sleep(Duration::from_millis(if badge.is_some() {
                160
            } else {
                650
            }));
        }
    });
}
#[test]
fn stopwatch_stays_on_its_display() {
    let screen = RECT { left: -1920, top: 0, right: 0, bottom: 1080 };
    for (label, size) in [("00:00.00", 14), ("10:00:00.00\nLap 12   00:07.00", 90)] {
        for place in [[0, 0], [1, 1], [2, 2]] {
            let (x, y, w, h) = time_place(label, size, place, screen);
            assert!(x >= -1920 && x + w <= 0 && y >= 0 && y + h <= 1080, "{place:?} {x} {y} {w} {h}");
        }
    }
}
#[test]
fn timer_keeps_hours() {
    assert_eq!(elapsed(7324), "02:02:04");
}
