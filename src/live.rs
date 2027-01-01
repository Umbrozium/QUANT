//! Live translation of a whole display. A window above everything else, which
//! lets clicks through, shows each text translated at its own place. Only parts
//! of the picture that changed are read again. Pictures never leave this PC,
//! the text goes to Google.
use super::{translator::{Languages, Translation}, *};
use std::collections::{HashMap, HashSet};
use std::ptr::null;
use windows_sys::Win32::{
    Foundation::{HWND, SIZE},
    System::LibraryLoader::GetModuleHandleW,
};

/// Width of the small picture that shows whether something changed.
const SMALL: u32 = 480;
/// Time between two looks, and between two requests to Google.
const LOOK: Duration = Duration::from_millis(220);
const REQUEST: Duration = Duration::from_millis(1100);
/// A video never stands still. After this long it is read anyway.
const MOVING: Duration = Duration::from_millis(700);
/// Longest text of one request.
const LETTERS: usize = 1200;
const SETTINGS: &str = "live-translation";
/// Texts that could not be read this often in a row end the translation.
const TRIES: u32 = 8;

/// The choices are saved, so the shortcut also works after a restart.
#[derive(Serialize, Deserialize, Clone)]
#[serde(default)]
pub struct Choice {
    pub agreed: bool,
    /// Language of the messages, for a start with the shortcut.
    pub english: bool,
    pub pair: Languages,
    pub display: usize,
}
impl Default for Choice {
    fn default() -> Self {
        Self { agreed: false, english: true, pair: Languages::unset(), display: 0 }
    }
}
impl Choice {
    /// Without a chosen language Windows reads with the wrong letters.
    fn ready(&self) -> bool {
        self.agreed && self.pair.ready() && self.pair.source != "auto"
    }
}
#[derive(Default)]
struct Shared {
    choice: Option<Choice>,
    /// Belongs to the running translation.
    active: Option<Arc<AtomicBool>>,
    count: usize,
    error: String,
}
static SHARED: Mutex<Shared> = Mutex::new(Shared { choice: None, active: None, count: 0, error: String::new() });
impl Shared {
    fn choice(&mut self) -> &mut Choice {
        self.choice.get_or_insert_with(|| {
            let file = fs::read(dir().join(format!("{SETTINGS}.json")));
            file.ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default()
        })
    }
}
pub fn choice() -> Choice {
    SHARED.lock().unwrap().choice().clone()
}
/// Keeps the choices of the page if they are new.
pub fn choose(agreed: bool, english: bool, pair: &Languages, display: usize) {
    let mut shared = SHARED.lock().unwrap();
    let old = shared.choice();
    if old.agreed == agreed && old.english == english && old.pair == *pair && old.display == display {
        return;
    }
    *old = Choice { agreed, english, pair: pair.clone(), display };
    if !cfg!(test) {
        let _ = write(SETTINGS, old);
    }
}
/// How many texts are translated on the screen now, or nothing while it is off.
pub fn running() -> Option<usize> {
    let shared = SHARED.lock().unwrap();
    shared.active.as_ref().map(|_| shared.count)
}
pub fn error() -> String {
    SHARED.lock().unwrap().error.clone()
}
pub fn stop() {
    if let Some(active) = SHARED.lock().unwrap().active.take() {
        active.store(false, SeqCst);
    }
}
pub fn start(ctx: &Context, en: bool) {
    stop();
    let active = Arc::new(AtomicBool::new(true));
    let choice = {
        let mut shared = SHARED.lock().unwrap();
        (shared.active, shared.count) = (Some(active.clone()), 0);
        shared.error.clear();
        shared.choice().clone()
    };
    let ctx = ctx.clone();
    std::thread::spawn(move || {
        let work = std::panic::AssertUnwindSafe(|| work(&choice, &active, en, &ctx));
        // After a crash the page must not say that it still runs.
        let result = std::panic::catch_unwind(work).unwrap_or_else(|_| {
            Err(tr(en, "Živý překlad se nečekaně ukončil. Zapni ho znovu.", "Live translation ended unexpectedly. Start it again.").into())
        });
        let mut shared = SHARED.lock().unwrap();
        // A newer start has its own flag.
        if shared.active.as_ref().is_some_and(|a| Arc::ptr_eq(a, &active)) {
            shared.active = None;
            shared.error = result.err().unwrap_or_default();
        }
        drop(shared);
        ctx.request_repaint();
    });
}
/// The shortcut. Without the languages or the permission to use Google it opens the page.
pub fn toggle(app: &AppHandle) {
    if running().is_some() {
        stop();
        app.ctx.request_repaint();
    } else if choice().ready() {
        let en = choice().english;
        start(&app.ctx, en);
    } else {
        let _ = app.emit("open-tool", "translate");
        app.visible(true);
    }
}

/// One text on the display. The place is counted from the corner of the display.
#[derive(Clone)]
struct Block {
    text: String,
    place: RECT,
    /// Height of one line.
    line: i32,
    rows: usize,
    paper: [u8; 3],
    ink: [u8; 3],
    /// The picture below has changed since it was read.
    old: bool,
}
fn meets(a: &RECT, b: &RECT) -> bool {
    a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom
}
fn union(a: &RECT, b: &RECT) -> RECT {
    RECT { left: a.left.min(b.left), top: a.top.min(b.top), right: a.right.max(b.right), bottom: a.bottom.max(b.bottom) }
}
/// Joins the lines of a paragraph, as half a sentence translates badly. Short
/// lines below each other are entries of a menu and stay alone.
fn blocks(lines: Vec<Line>) -> Vec<Block> {
    let mut out: Vec<(Block, RECT)> = Vec::new();
    for Line { text, place } in lines {
        let high = place.bottom - place.top;
        let follows = |(block, last): &&mut (Block, RECT)| {
            let (gap, ratio) = (place.top - last.bottom, high as f32 / block.line as f32);
            let full = last.right - last.left;
            (place.left - block.place.left).abs() < high
                && gap > -high / 3
                && gap < high * 4 / 5
                && (0.65..1.5).contains(&ratio)
                && full > high * 12
                && full * 4 > (block.place.right - block.place.left) * 3
        };
        if let Some((block, last)) = out.iter_mut().rev().find(follows) {
            // A word that is divided at the end of the line becomes whole again.
            if block.text.ends_with('-') && text.starts_with(char::is_lowercase) {
                block.text.pop();
            } else {
                block.text.push(' ');
            }
            block.text += &text;
            block.place = union(&block.place, &place);
            (block.rows, *last) = (block.rows + 1, place);
        } else {
            let block = Block { text, place, line: high.max(1), rows: 1, paper: [0; 3], ink: [255; 3], old: false };
            out.push((block, place));
        }
    }
    out.into_iter().map(|(block, _)| block).collect()
}
/// Whether a text is worth a translation. Addresses, codes and numbers stay on this PC.
fn worth(text: &str) -> bool {
    let letters = text.chars().filter(|c| c.is_alphabetic()).count();
    let signs = text.chars().filter(|c| !c.is_whitespace()).count();
    let code = |word: &str| {
        let long = word.chars().count() > 30 && word.is_ascii();
        // A mix such as "x7Kp29Qa" may be a password or a key.
        let mixed = word.len() > 7 && word.chars().filter(char::is_ascii_digit).count() > 1 && word.chars().any(|c| c.is_ascii_alphabetic());
        long || mixed || word.contains('@') || word.contains("://") || word.contains('\\')
    };
    letters > 1 && letters * 2 > signs && !text.split_whitespace().any(code)
}
/// The most common colour in a part of the picture and the one of the letters on it.
fn colors(img: &image::RgbImage, place: &RECT) -> ([u8; 3], [u8; 3]) {
    let mut seen: HashMap<[u8; 3], (u32, [u32; 3])> = HashMap::new();
    let step = (((place.right - place.left) * (place.bottom - place.top)) as f32 / 3000.).sqrt().ceil().max(1.) as usize;
    let (w, h) = (img.width() as i32, img.height() as i32);
    for y in (place.top.max(0)..place.bottom.min(h)).step_by(step) {
        for x in (place.left.max(0)..place.right.min(w)).step_by(step) {
            let p = img.get_pixel(x as u32, y as u32).0;
            let (count, sum) = seen.entry(p.map(|v| v >> 4)).or_default();
            *count += 1;
            (0..3).for_each(|i| sum[i] += u32::from(p[i]));
        }
    }
    let mean = |(count, sum): &(u32, [u32; 3])| sum.map(|v| (v / count) as u8);
    let Some(paper) = seen.values().max_by_key(|v| v.0).map(mean) else { return ([0; 3], [255; 3]) };
    let far = |c: &[u8; 3]| (0..3).map(|i| i32::from(c[i]).abs_diff(i32::from(paper[i])).pow(2)).sum::<u32>();
    // Edges of letters are mixed colours, so the farthest one that is not rare counts.
    let total: u32 = seen.values().map(|v| v.0).sum();
    let ink = seen.values().filter(|v| v.0 * 60 >= total).map(mean).max_by_key(far);
    let bright = paper.map(u32::from).iter().zip([3, 6, 1]).map(|(v, n)| v * n).sum::<u32>() > 1300;
    (paper, ink.filter(|c| far(c) > 9000).unwrap_or(if bright { [0; 3] } else { [255; 3] }))
}
/// Smallest part of the display with all changes between two small pictures.
fn changes(a: &image::RgbImage, b: &image::RgbImage, within: Option<RECT>) -> Option<RECT> {
    if a.dimensions() != b.dimensions() {
        return Some(RECT { left: 0, top: 0, right: b.width() as i32, bottom: b.height() as i32 });
    }
    let (w, h) = (b.width() as i32, b.height() as i32);
    let r = within.unwrap_or(RECT { left: 0, top: 0, right: w, bottom: h });
    let mut out: Option<RECT> = None;
    let mut count = 0;
    for y in r.top.max(0)..r.bottom.min(h) {
        let row = |img: &image::RgbImage| {
            let left = r.left.clamp(0, w);
            let start = ((y * w + left) * 3) as usize;
            img.as_raw()[start..start + ((r.right.min(w) - left).max(0) * 3) as usize].to_vec()
        };
        let (one, two) = (row(a), row(b));
        if one == two {
            continue;
        }
        for (x, (p, q)) in one.chunks_exact(3).zip(two.chunks_exact(3)).enumerate() {
            if p.iter().zip(q).any(|(p, q)| p.abs_diff(*q) > 20) {
                let x = x as i32 + r.left.max(0);
                let dot = RECT { left: x, top: y, right: x + 1, bottom: y + 1 };
                out = Some(out.map_or(dot, |o| union(&o, &dot)));
                count += 1;
            }
        }
    }
    // One or two dots are a blinking text cursor.
    out.filter(|_| count > 2)
}
/// Texts that need a translation, the ones near the mouse first.
fn wanted(blocks: &[Block], known: &HashMap<String, String>, at: POINT) -> Vec<String> {
    let far = |b: &&Block| {
        let x = (b.place.left - at.x).max(at.x - b.place.right).max(0);
        let y = (b.place.top - at.y).max(at.y - b.place.bottom).max(0);
        i64::from(x).pow(2) + i64::from(y).pow(2)
    };
    let mut open: Vec<_> = blocks.iter().filter(|b| !known.contains_key(&b.text) && worth(&b.text)).collect();
    open.sort_by_key(far);
    let (mut out, mut size, mut seen) = (Vec::new(), 0, HashSet::new());
    for block in open {
        let length = block.text.chars().count() + 1;
        if length <= LETTERS && size + length > LETTERS {
            break;
        }
        if length <= LETTERS && seen.insert(&block.text) {
            size += length;
            out.push(block.text.clone());
        }
    }
    out
}

/// Keeps a window out of recordings and screenshots, then makes it transparent for
/// `draw`. Windows refuses the first step once a window is layered.
unsafe fn hide_and_layer(window: HWND) -> bool {
    unsafe {
        let hidden = SetWindowDisplayAffinity(window, WDA_EXCLUDEFROMCAPTURE) != 0;
        SetWindowLongPtrW(window, GWL_EXSTYLE, GetWindowLongPtrW(window, GWL_EXSTYLE) | WS_EX_LAYERED as isize);
        hidden
    }
}
/// The window with the translations, as large as the display.
struct Glass {
    window: HWND,
    dc: HDC,
    bitmap: HBITMAP,
    before: HGDIOBJ,
    bits: *mut u8,
    screen: RECT,
}
impl Glass {
    fn new(screen: RECT, en: bool) -> Result<Self> {
        unsafe {
            let class = WNDCLASSW {
                lpfnWndProc: Some(DefWindowProcW),
                hInstance: GetModuleHandleW(null()),
                lpszClassName: windows_sys::w!("QUANTLiveTranslation"),
                ..Default::default()
            };
            RegisterClassW(&class);
            let window = CreateWindowExW(
                WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT,
                class.lpszClassName, null(), WS_POPUP, screen.left, screen.top, 0, 0,
                null_mut(), null_mut(), class.hInstance, null(),
            );
            if window.is_null() {
                return Err("Window".into());
            }
            let (w, h) = (screen.right - screen.left, screen.bottom - screen.top);
            let dc = CreateCompatibleDC(null_mut());
            let mut bits = null_mut();
            let bitmap = crate::shot::dib(dc, w, h, &mut bits);
            let before = if bitmap.is_null() { null_mut() } else { SelectObject(dc, bitmap) };
            let glass = Self { window, dc, bitmap, before, bits: bits.cast(), screen };
            if bitmap.is_null() {
                return Err("Memory".into());
            }
            // Without this it would read and translate its own translations.
            if !hide_and_layer(window) {
                return Err(tr(en, "Živý překlad potřebuje Windows 10 verze 2004 nebo novější.", "Live translation needs Windows 10 version 2004 or newer.").into());
            }
            Ok(glass)
        }
    }
    /// Draws the translations and returns their number. The label on top says that it
    /// runs, or what is wrong.
    fn draw(&mut self, blocks: &[Block], known: &HashMap<String, String>, note: &str) -> usize {
        let (w, h) = (self.screen.right - self.screen.left, self.screen.bottom - self.screen.top);
        let mut count = 0;
        unsafe {
            GdiFlush();
            std::slice::from_raw_parts_mut(self.bits, (w * h * 4) as usize).fill(0);
            SetBkMode(self.dc, TRANSPARENT as _);
            let mut areas = Vec::new();
            for block in blocks.iter().filter(|b| !b.old) {
                let Some(text) = known.get(&block.text).filter(|t| !t.is_empty() && !same(t, &block.text)) else { continue };
                // A longer translation may use the free space on the right.
                let free = blocks.iter().filter(|b| b.place.top < block.place.bottom && b.place.bottom > block.place.top && b.place.left >= block.place.right);
                let end = free.map(|b| b.place.left - 8).min().unwrap_or(w).min(w);
                areas.push(self.text(text, block, end.max(block.place.right)));
                count += 1;
            }
            let (half, ink) = if note.is_empty() { (24, [98, 235, 172]) } else { (150, [255, 120, 120]) };
            let label = Block { text: String::new(), place: RECT { left: w / 2 - half, top: 3, right: w / 2 + half, bottom: 19 }, line: 12, rows: 1, paper: [18, 18, 22], ink, old: false };
            areas.push(self.text(if note.is_empty() { "● Live" } else { note }, &label, label.place.right));
            GdiFlush();
            // GDI knows no transparency, so the drawn parts become solid here.
            let bits = std::slice::from_raw_parts_mut(self.bits, (w * h * 4) as usize);
            for r in areas.into_iter().filter(|r| r.left < w && r.right > 0) {
                for y in r.top.max(0)..r.bottom.min(h) {
                    let row = &mut bits[((y * w + r.left.max(0)) * 4) as usize..((y * w + r.right.min(w)) * 4) as usize];
                    row.chunks_exact_mut(4).for_each(|p| p[3] = 255);
                }
            }
            #[cfg(test)]
            DRAWN.lock().unwrap().push((count, bits.to_vec()));
            let blend = BLENDFUNCTION { BlendOp: AC_SRC_OVER as u8, BlendFlags: 0, SourceConstantAlpha: 255, AlphaFormat: AC_SRC_ALPHA as u8 };
            let (at, size, from) = (POINT { x: self.screen.left, y: self.screen.top }, SIZE { cx: w, cy: h }, POINT::default());
            UpdateLayeredWindow(self.window, null_mut(), &at, &size, self.dc, &from, 0, &blend, ULW_ALPHA);
            SetWindowPos(self.window, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
        }
        count
    }
    /// Draws one text over its original, as large as it fits. Returns the used place.
    unsafe fn text(&self, text: &str, block: &Block, end: i32) -> RECT {
        unsafe {
            let p = block.place;
            let (wide, high) = (p.right - p.left, p.bottom - p.top);
            let most = if block.rows == 1 { (end - p.left).min(wide * 8 / 5) } else { wide };
            let mut letters: Vec<u16> = text.encode_utf16().collect();
            let flags = DT_NOPREFIX | if block.rows == 1 { DT_SINGLELINE } else { DT_WORDBREAK };
            // The place of a line ends at its letters, a font is a little larger.
            let mut size = (block.line as f32 * 1.05) as i32;
            loop {
                let font = CreateFontW(
                    -size, 0, 0, 0, FW_NORMAL as _, 0, 0, 0,
                    DEFAULT_CHARSET as _, 0, 0, ANTIALIASED_QUALITY as _, 0, windows_sys::w!("Segoe UI"),
                );
                let old = SelectObject(self.dc, font);
                let mut needed = RECT { left: 0, top: 0, right: most, bottom: 0 };
                let tall = DrawTextW(self.dc, letters.as_mut_ptr(), letters.len() as i32, &mut needed, flags | DT_CALCRECT);
                let fits = needed.right <= most && tall <= high + block.line / 2;
                if fits || size <= 9 {
                    let place = RECT { left: p.left - 3, top: p.top - 2, right: p.left + needed.right.clamp(wide, most.max(wide)) + 3, bottom: p.bottom + 3 };
                    let brush = CreateSolidBrush(colorref(block.paper));
                    FillRect(self.dc, &place, brush);
                    DeleteObject(brush);
                    SetTextColor(self.dc, colorref(block.ink));
                    let mut area = RECT { left: p.left, top: p.top + (high - tall) / 2, right: place.right, bottom: place.bottom };
                    DrawTextW(self.dc, letters.as_mut_ptr(), letters.len() as i32, &mut area, flags | DT_END_ELLIPSIS);
                    SelectObject(self.dc, old);
                    DeleteObject(font);
                    return place;
                }
                SelectObject(self.dc, old);
                DeleteObject(font);
                size = (size * 9 / 10).max(9);
            }
        }
    }
}
impl Drop for Glass {
    fn drop(&mut self) {
        unsafe {
            if !self.bitmap.is_null() {
                SelectObject(self.dc, self.before);
                DeleteObject(self.bitmap);
            }
            DeleteDC(self.dc);
            DestroyWindow(self.window);
        }
    }
}
fn colorref([r, g, b]: [u8; 3]) -> u32 {
    u32::from(r) | u32::from(g) << 8 | u32::from(b) << 16
}
/// A text that is in the target language already comes back the same.
fn same(a: &str, b: &str) -> bool {
    let plain = |s: &str| s.chars().filter(|c| c.is_alphanumeric()).flat_map(char::to_lowercase).collect::<String>();
    plain(a) == plain(b)
}

type Answer = (Vec<String>, Result<Translation>);
/// Everything that is known about the display while the translation runs.
struct Screen {
    place: RECT,
    /// The small picture when the display was read last, and at the last look.
    read: Option<image::RgbImage>,
    seen: Option<image::RgbImage>,
    /// Since when something waits to be read.
    waits: Option<Instant>,
    blocks: Vec<Block>,
}
impl Screen {
    /// Pixels of the display for each pixel of the small picture.
    fn scale(&self, small: &image::RgbImage) -> f32 {
        (self.place.right - self.place.left) as f32 / small.width() as f32
    }
    /// Compares the display with the last picture. Texts that changed disappear at
    /// once. Returns the part that should be read again now.
    fn look(&mut self, small: image::RgbImage) -> (bool, Option<RECT>) {
        let scale = self.scale(&small);
        let all = RECT { left: 0, top: 0, right: self.place.right - self.place.left, bottom: self.place.bottom - self.place.top };
        let still = self.seen.as_ref().is_some_and(|seen| changes(seen, &small, None).is_none());
        let changed = match &self.read {
            Some(read) => changes(read, &small, None),
            None => Some(RECT { left: 0, top: 0, right: small.width() as i32, bottom: small.height() as i32 }),
        };
        let Some(changed) = changed else {
            // It looks as before again, for example after a menu closed.
            let back = self.blocks.iter_mut().fold(false, |any, b| std::mem::take(&mut b.old) || any);
            (self.waits, self.seen) = (None, Some(small));
            return (back, None);
        };
        let mut hidden = false;
        if let Some(read) = &self.read {
            for block in self.blocks.iter_mut().filter(|b| !b.old) {
                let part = |n: i32| (n as f32 / scale) as i32;
                let place = RECT { left: part(block.place.left), top: part(block.place.top), right: part(block.place.right) + 1, bottom: part(block.place.bottom) + 1 };
                block.old = changes(read, &small, Some(place)).is_some();
                hidden |= block.old;
            }
        }
        let since = *self.waits.get_or_insert_with(Instant::now);
        self.seen = Some(small);
        if self.read.is_some() && !still && since.elapsed() < MOVING {
            return (hidden, None);
        }
        // Some space around it, so no letter is cut. Texts that reach into it are read whole.
        let near = |n: i32, more: i32| (n as f32 * scale) as i32 + more;
        let mut part = RECT { left: near(changed.left, -24), top: near(changed.top, -24), right: near(changed.right, 24), bottom: near(changed.bottom, 24) };
        while let Some(block) = self.blocks.iter().find(|b| meets(&b.place, &part) && !inside(&b.place, &part)) {
            let p = block.place;
            part = union(&part, &RECT { left: p.left - 8, top: p.top - 8, right: p.right + 8, bottom: p.bottom + 8 });
        }
        // Windows reads nothing below 40 pixels.
        part = union(&part, &RECT { left: part.left, top: part.top, right: part.left + 64, bottom: part.top + 64 });
        let left = part.left.clamp(0, (all.right - 64).max(0));
        let top = part.top.clamp(0, (all.bottom - 64).max(0));
        (hidden, Some(RECT { left, top, right: part.right.min(all.right), bottom: part.bottom.min(all.bottom) }))
    }
    /// Everything has to be read again.
    fn forget(&mut self) {
        (self.read, self.seen, self.waits) = (None, None, None);
        self.blocks.clear();
    }
    /// Replaces the texts inside a part of the display.
    fn take(&mut self, img: &image::RgbImage, part: RECT, lines: Vec<Line>) {
        self.blocks.retain(|b| !meets(&b.place, &part));
        for mut block in blocks(lines) {
            (block.paper, block.ink) = colors(img, &block.place);
            let p = &mut block.place;
            *p = RECT { left: p.left + part.left, top: p.top + part.top, right: p.right + part.left, bottom: p.bottom + part.top };
            self.blocks.push(block);
        }
        self.read = self.seen.clone();
        self.waits = None;
    }
}
fn inside(a: &RECT, b: &RECT) -> bool {
    a.left >= b.left && a.top >= b.top && a.right <= b.right && a.bottom <= b.bottom
}
fn work(choice: &Choice, active: &Arc<AtomicBool>, en: bool, ctx: &Context) -> Result<()> {
    wasapi::initialize_mta().ok().map_err(err)?;
    let result = follow(choice, active, en, ctx);
    unsafe { wasapi::deinitialize() };
    result
}
/// Translates the display and starts again when a game changes its resolution.
fn follow(choice: &Choice, active: &Arc<AtomicBool>, en: bool, ctx: &Context) -> Result<()> {
    if !readable(&choice.pair.source) {
        let name = Languages::name(&choice.pair.source, en);
        return Err(tr(
            en,
            "Windows zatím neumí číst jazyk {}. Přidej ho v Nastavení Windows > Čas a jazyk > Jazyk, včetně rozpoznávání textu.",
            "Windows cannot read {} yet. Add it in Windows Settings > Time & language > Language, with text recognition.",
        ).replace("{}", &name));
    }
    let count = monitors().len();
    while active.load(SeqCst) {
        let screens = monitors();
        // With another number of displays this could be a different one, whose
        // text should not go to Google unasked.
        let place = screens.get(choice.display).filter(|_| screens.len() == count).ok_or_else(|| {
            tr(en, "Změna monitoru. Zapni překlad znovu.", "The display changed. Start the translation again.")
        })?;
        translate(*place, choice, active, en, ctx)?;
        // The other displays may still be moving.
        std::thread::sleep(Duration::from_millis(if active.load(SeqCst) { 700 } else { 0 }));
    }
    Ok(())
}
/// Runs until it is stopped or the display has another size or place.
fn translate(place: RECT, choice: &Choice, active: &Arc<AtomicBool>, en: bool, ctx: &Context) -> Result<()> {
    let mut glass = Glass::new(place, en)?;
    let mut screen = Screen { place, read: None, seen: None, waits: None, blocks: Vec::new() };
    let mut known: HashMap<String, String> = HashMap::new();
    let mut request: Option<mpsc::Receiver<Answer>> = None;
    let (mut asked, mut looked): (Option<Instant>, Option<Instant>) = (None, None);
    // After a failure the next requests wait longer. An answer in one piece for
    // several texts cannot be divided, then each one goes alone.
    let (mut failures, mut most) = (0, usize::MAX);
    let (mut unread, mut note) = (0, String::new());
    let mut draw = true;
    while active.load(SeqCst) {
        unsafe {
            let mut msg = MSG::default();
            while PeekMessageW(&mut msg, null_mut(), 0, 0, PM_REMOVE) != 0 {
                DispatchMessageW(&msg);
            }
        }
        if looked.is_none_or(|t| t.elapsed() >= LOOK) {
            // The test translates a window of its own instead of a display.
            if !cfg!(test) && !monitors().iter().any(|m| inside(m, &place) && inside(&place, m)) {
                return Ok(());
            }
            looked = Some(Instant::now());
            // Windows shows no picture while it is locked or asks for an administrator.
            let Ok(small) = grab(place, SMALL) else {
                screen.forget();
                glass.draw(&screen.blocks, &known, &note);
                std::thread::sleep(LOOK);
                continue;
            };
            let (hidden, part) = screen.look(small);
            draw |= hidden;
            if let Some(part) = part {
                if hidden {
                    // The old translation must not stay while the new text is read.
                    glass.draw(&screen.blocks, &known, &note);
                }
                let area = RECT { left: part.left + place.left, top: part.top + place.top, right: part.right + place.left, bottom: part.bottom + place.top };
                // Without a picture the next look tries it again.
                if let Ok(img) = grab(area, 8192) {
                    match read_lines(&img, &choice.pair.source) {
                        Ok(lines) => {
                            unread = 0;
                            screen.take(&img, part, lines);
                            draw = true;
                        }
                        Err(_) if unread < TRIES => unread += 1,
                        Err(e) => return Err(format!("{} · {e}", tr(en, "Zkontroluj jazyk OCR ve Windows", "Check the installed Windows OCR language"))),
                    }
                }
                looked = Some(Instant::now());
            }
        }
        if let Some(answer) = request.as_ref().and_then(|rx| rx.try_recv().ok()) {
            request = None;
            match answer {
                (texts, Ok(answer)) => {
                    failures = 0;
                    note.clear();
                    let rows: Vec<_> = answer.text.lines().collect();
                    if rows.len() == texts.len() {
                        known.extend(texts.into_iter().zip(rows.iter().map(|r| r.trim().to_owned())));
                        most = usize::MAX;
                    } else if texts.len() == 1 {
                        known.insert(texts[0].clone(), rows.join(" "));
                    } else {
                        most = (texts.len() / 2).max(1);
                    }
                    draw = true;
                }
                (_, Err(e)) => {
                    failures += 1;
                    if failures > 3 || e.contains("HTTP 429") {
                        return Err(e);
                    }
                    note = tr(en, "Google neodpovídá, zkouším to znovu", "No answer from Google, trying again").into();
                    draw = true;
                }
            }
        }
        let pause = REQUEST * (1 << (failures * 2));
        if request.is_none() && asked.is_none_or(|t| t.elapsed() >= pause) {
            let mut at = POINT::default();
            unsafe { GetCursorPos(&mut at) };
            let mut texts = wanted(&screen.blocks, &known, POINT { x: at.x - place.left, y: at.y - place.top });
            texts.truncate(most);
            if !texts.is_empty() {
                let (tx, rx) = mpsc::channel();
                let (pair, active) = (choice.pair.clone(), active.clone());
                std::thread::spawn(move || {
                    let answer = pair.translate(&texts.join("\n"), &active, en, false);
                    let _ = tx.send((texts, answer));
                });
                (request, asked) = (Some(rx), Some(Instant::now()));
            }
        }
        if std::mem::take(&mut draw) {
            let count = glass.draw(&screen.blocks, &known, &note);
            SHARED.lock().unwrap().count = count;
            ctx.request_repaint();
        }
        // A day of chat must not fill the memory.
        if known.len() > 5000 {
            known.retain(|text, _| screen.blocks.iter().any(|b| b.text == *text));
        }
        std::thread::sleep(Duration::from_millis(30));
    }
    Ok(())
}

#[cfg(test)]
fn line(text: &str, x: i32, y: i32, w: i32) -> Line {
    Line { text: text.into(), place: RECT { left: x, top: y, right: x + w, bottom: y + 20 } }
}
#[test]
fn paragraphs_join_and_menus_do_not() {
    let read = blocks(vec![
        line("File", 10, 10, 40), line("Edit", 10, 36, 40), line("View", 10, 62, 40),
        line("This is a long sentence that goes on in the next", 200, 10, 500), line("line and has a di-", 201, 36, 480),
        line("vided word.", 200, 62, 120), line("A new paragraph", 200, 120, 160),
    ]);
    let texts: Vec<_> = read.iter().map(|b| b.text.as_str()).collect();
    assert_eq!(texts, ["File", "Edit", "View", "This is a long sentence that goes on in the next line and has a divided word.", "A new paragraph"]);
    assert_eq!((read[3].rows, read[3].place.bottom), (3, 82));
}
#[test]
fn private_and_useless_texts_stay_here() {
    for text in ["12:45", "a", "", "someone@example.com", "https://example.com/a", r"C:\Users\me", "Key x7Kp29Qa41", "= = b ="] {
        assert!(!worth(text), "{text}");
    }
    for text in ["Open", "Level 12", "Ready?", "開く", "Save as… (Ctrl+S)"] {
        assert!(worth(text), "{text}");
    }
}
#[test]
fn nearest_texts_go_first_and_only_once() {
    let mut list = blocks(vec![line("Far away", 900, 900, 80), line("Near", 100, 100, 40), line("Near", 100, 300, 40), line("Known", 90, 90, 40)]);
    let known = HashMap::from([("Known".to_owned(), "Bekannt".to_owned())]);
    let at = POINT { x: 110, y: 110 };
    assert_eq!(wanted(&list, &known, at), ["Near", "Far away"]);
    list[1].text = "word ".repeat(230);
    list[2].text = "other ".repeat(30);
    assert_eq!(wanted(&list, &known, at).len(), 1);
}
#[test]
fn only_changed_texts_are_read_again() {
    let place = RECT { left: 0, top: 0, right: 960, bottom: 540 };
    let mut screen = Screen { place, read: None, seen: None, waits: None, blocks: Vec::new() };
    let empty = image::RgbImage::new(480, 270);
    let (_, all) = screen.look(empty.clone());
    let all = all.unwrap();
    assert_eq!((all.left, all.top, all.right, all.bottom), (0, 0, 960, 540));
    let picture = image::RgbImage::new(960, 540);
    screen.take(&picture, all, vec![line("One", 20, 20, 100), line("Two", 600, 400, 100)]);
    assert!(matches!(screen.look(empty.clone()), (false, None)));
    // The second text changes. It disappears at once and is read when the picture rests.
    let mut other = empty.clone();
    (310..330).for_each(|x| other.put_pixel(x, 205, image::Rgb([200; 3])));
    assert!(matches!(screen.look(other.clone()), (true, None)));
    assert!(!screen.blocks[0].old && screen.blocks[1].old);
    let part = screen.look(other.clone()).1.unwrap();
    assert!(inside(&screen.blocks[1].place, &part) && !meets(&screen.blocks[0].place, &part));
    screen.take(&picture, part, Vec::new());
    assert_eq!(screen.blocks.len(), 1);
    // A blinking cursor is no change.
    other.put_pixel(20, 20, image::Rgb([255; 3]));
    assert!(matches!(screen.look(other), (false, None)));
}
#[test]
fn letters_keep_their_colors() {
    let mut img = image::RgbImage::from_pixel(100, 20, image::Rgb([20, 30, 40]));
    (0..100).step_by(5).for_each(|x| (4..16).for_each(|y| img.put_pixel(x, y, image::Rgb([250, 200, 10]))));
    let (paper, ink) = colors(&img, &RECT { left: 0, top: 0, right: 100, bottom: 20 });
    assert_eq!((paper, ink), ([20, 30, 40], [250, 200, 10]));
}
#[test]
fn languages_are_chosen_by_hand() {
    let mut choice = Choice::default();
    choice.agreed = true;
    assert!(!choice.ready());
    choice.pair = Languages { source: "auto".into(), target: "de".into() };
    assert!(!choice.ready());
    choice.pair.source = "en".into();
    assert!(choice.ready());
    // A damaged or older file does not stop the page.
    assert!(!serde_json::from_str::<Choice>("{}").unwrap().ready());
    wasapi::initialize_mta().ok().unwrap();
    assert!(readable("en") && readable("de"));
    unsafe { wasapi::deinitialize() };
}
/// Texts and changes at every place, also over the edges, in many sizes.
#[test]
fn strange_places_do_not_crash() {
    let mut state = 7u32;
    let mut next = |most: i32| {
        state = state.wrapping_mul(1_103_515_245).wrapping_add(12345);
        (state >> 16) as i32 % most
    };
    for (w, h) in [(960, 540), (100, 700), (2560, 90), (64, 64)] {
        let place = RECT { left: -w, top: 0, right: 0, bottom: h };
        let mut glass = Glass::new(place, true).unwrap();
        let note = String::new();
        let mut screen = Screen { place, read: None, seen: None, waits: None, blocks: Vec::new() };
        let small = (480, (480 * h / w).max(1));
        for round in 0..60 {
            let mut picture = image::RgbImage::new(small.0 as u32, small.1 as u32);
            for _ in 0..next(200) {
                picture.put_pixel(next(small.0) as u32, next(small.1) as u32, image::Rgb([255; 3]));
            }
            if let Some(part) = screen.look(picture).1 {
                assert!(part.left >= 0 && part.top >= 0 && part.right <= w && part.bottom <= h && part.right > part.left && part.bottom > part.top);
                let img = image::RgbImage::new((part.right - part.left) as u32, (part.bottom - part.top) as u32);
                let lines = (0..next(12)).map(|i| {
                    let (x, y) = (next(w + 40) - 20, next(h + 40) - 20);
                    let text = ["Hello", "", "Ä 日本 🎮", "A long text that needs several rows here"][i as usize % 4];
                    Line { text: text.into(), place: RECT { left: x, top: y, right: x + 1 + next(w), bottom: y + 1 + next(60) } }
                });
                screen.take(&img, part, lines.collect());
            }
            let known: HashMap<_, _> = screen.blocks.iter().map(|b| (b.text.clone(), ["", "Hallo 🎮", "Ein sehr langer Text ohne Platz"][round % 3].to_owned())).collect();
            glass.draw(&screen.blocks, &known, &note);
            wanted(&screen.blocks, &HashMap::new(), POINT { x: next(9000) - 4000, y: 0 });
            if round % 20 == 19 {
                screen.forget();
            }
        }
    }
}
/// Every picture that was drawn, as the window itself cannot be captured.
#[cfg(test)]
static DRAWN: Mutex<Vec<(usize, Vec<u8>)>> = Mutex::new(Vec::new());
/// Shows a window with English text, translates only this window with Google, changes
/// the text and saves what is seen into the folder in QUANT_LIVE:
/// `cargo test -- --ignored --nocapture live_translation_follows_a_window`.
#[test]
#[ignore = "Shows a window and asks Google"]
fn live_translation_follows_a_window() {
    let folder = PathBuf::from(std::env::var_os("QUANT_LIVE").unwrap());
    let place = RECT { left: 60, top: 60, right: 1020, bottom: 460 };
    let (w, h) = (place.right - place.left, place.bottom - place.top);
    let window = unsafe {
        CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE, windows_sys::w!("STATIC"), null(), WS_POPUP, place.left, place.top, w, h, null_mut(), null_mut(), null_mut(), null())
    };
    let paint = |rows: &[(i32, i32, i32, &str)]| unsafe {
        ShowWindow(window, SW_SHOWNOACTIVATE);
        let dc = GetDC(window);
        let brush = CreateSolidBrush(colorref([24, 32, 58]));
        FillRect(dc, &RECT { left: 0, top: 0, right: w, bottom: h }, brush);
        DeleteObject(brush);
        SetBkMode(dc, TRANSPARENT as _);
        SetTextColor(dc, colorref([240, 230, 200]));
        for (x, y, size, text) in rows {
            let font = CreateFontW(-size, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, windows_sys::w!("Segoe UI"));
            let old = SelectObject(dc, font);
            let mut text: Vec<u16> = text.encode_utf16().collect();
            DrawTextW(dc, text.as_mut_ptr(), text.len() as i32, &mut RECT { left: *x, top: *y, right: w, bottom: h }, DT_NOPREFIX);
            SelectObject(dc, old);
            DeleteObject(font);
        }
        ReleaseDC(window, dc);
    };
    let active = Arc::new(AtomicBool::new(true));
    let choice = Choice { agreed: true, english: true, pair: Languages { source: "en".into(), target: "de".into() }, display: 0 };
    let start = Instant::now();
    let save = |name: &str| {
        let mut img = grab(place, 4096).unwrap();
        let drawn = DRAWN.lock().unwrap();
        for (p, over) in img.pixels_mut().zip(drawn.last().unwrap().1.chunks_exact(4)).filter(|(_, o)| o[3] > 0) {
            p.0 = [over[2], over[1], over[0]];
        }
        img.save(folder.join(name)).unwrap();
    };
    let count = || DRAWN.lock().unwrap().last().map_or(0, |d| d.0);
    let until = |n: usize| {
        let start = Instant::now();
        while count() != n && start.elapsed() < Duration::from_secs(8) {
            std::thread::sleep(Duration::from_millis(5));
        }
        start.elapsed()
    };
    let menu = [(30, 20, 20, "New game"), (30, 60, 20, "Settings"), (30, 100, 20, "Leave the castle")];
    paint(&[&menu[..], &[(330, 40, 24, "The old king has been waiting for you since the morning\nand he does not look happy about it at all, my friend."), (330, 200, 34, "Press the button to continue")]].concat());
    std::thread::sleep(Duration::from_millis(150));
    let thread = {
        let (active, choice) = (active.clone(), choice.clone());
        std::thread::spawn(move || {
            wasapi::initialize_mta().ok().unwrap();
            translate(place, &choice, &active, true, &Context::default())
        })
    };
    println!("5 texts after {:?}", until(5));
    save("1.png");
    // Only the sentence changes. The others stay where they are.
    paint(&[&menu[..], &[(330, 40, 24, "Now he smiles and gives you a golden key for the gate."), (330, 200, 34, "Press the button to continue")]].concat());
    println!("old text gone after {:?}", until(4));
    println!("new text after {:?}", until(5));
    save("2.png");
    std::thread::sleep(Duration::from_millis(1500));
    let drawn = DRAWN.lock().unwrap().len();
    std::thread::sleep(Duration::from_millis(1000));
    assert_eq!(DRAWN.lock().unwrap().len(), drawn, "it draws although nothing changed");
    active.store(false, SeqCst);
    println!("{:?} in {:?}", thread.join().unwrap(), start.elapsed());
    unsafe { DestroyWindow(window) };
    assert_eq!(count(), 5);
}
/// Draws one text and measures it: `cargo test -- --ignored live_translation_on_screen`.
#[test]
#[ignore = "Shows a window and translations on the screen for a moment"]
fn live_translation_on_screen() {
    let mut glass = Glass::new(monitors()[0], true).unwrap();
    let place = RECT { left: 100, top: 100, right: 700, bottom: 130 };
    let block = Block { text: "Hello".into(), place, line: 26, rows: 1, paper: [30, 60, 120], ink: [255; 3], old: false };
    let known = HashMap::from([("Hello".to_owned(), "Ein übersetzter Satz über dem Bildschirm".to_owned())]);
    let before = grab(monitors()[0], 480).unwrap();
    let start = Instant::now();
    for _ in 0..20 {
        assert_eq!(glass.draw(std::slice::from_ref(&block), &known, ""), 1);
    }
    println!("{:?} per picture", start.elapsed() / 20);
    std::thread::sleep(Duration::from_millis(300));
    let w = (glass.screen.right - glass.screen.left) as usize;
    let bits = unsafe { std::slice::from_raw_parts(glass.bits, w * 200 * 4) };
    assert_eq!(bits[(101 * w + 690) * 4..][..4], [120, 60, 30, 255]);
    assert_eq!(bits[(180 * w + 690) * 4 + 3], 0);
    // The translations are not part of the picture that is read.
    let small = RECT { left: 18, top: 18, right: 130, bottom: 25 };
    println!("own window seen: {:?}", changes(&before, &grab(monitors()[0], 480).unwrap(), Some(small)).is_some());
}
/// Turns the translation on and off quickly, as with a held shortcut. A place without
/// text in the picture of the display is not needed: nothing is sent, as it stops first.
#[test]
#[ignore = "Shows an empty window on the screen for a moment"]
fn quick_starts_and_stops_leave_nothing_behind() {
    let handles = || unsafe {
        use windows_sys::Win32::System::Threading::{GetCurrentProcess, GetGuiResources};
        GetGuiResources(GetCurrentProcess(), 0)
    };
    choose(true, true, &Languages { source: "en".into(), target: "en".into() }, 0);
    let round = || {
        for i in 0..15 {
            start(&Context::default(), true);
            std::thread::sleep(Duration::from_millis(i * 12));
            stop();
        }
        std::thread::sleep(Duration::from_millis(1500));
    };
    round();
    let before = handles();
    round();
    round();
    let after = handles();
    println!("{before} -> {after} drawing objects, error: {:?}", error());
    assert!(running().is_none() && error().is_empty() && after <= before + 3);
    // An unknown display is an error and never another display.
    choose(true, true, &Languages { source: "en".into(), target: "en".into() }, 99);
    start(&Context::default(), true);
    std::thread::sleep(Duration::from_millis(500));
    assert!(running().is_none() && !error().is_empty());
}
