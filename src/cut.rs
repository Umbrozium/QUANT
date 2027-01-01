//! Video cutter: trim the ends, split the video and remove parts. What stays is
//! saved as one clip.
use super::*;

/// The shortest part, so its two handles never meet.
const SHORTEST: f64 = 0.1;
/// How close to an edge the pointer grabs it.
const REACH: f32 = 12.;

/// Seconds as 1:02:03.45, without hours for short videos.
fn clock(at: f64) -> String {
    let n = (at * 100.).round() as u64;
    let (h, m, s, c) = (n / 360_000, n / 6000 % 60, n / 100 % 60, n % 100);
    if h > 0 {
        format!("{h}:{m:02}:{s:02}.{c:02}")
    } else {
        format!("{m:02}:{s:02}.{c:02}")
    }
}
/// Reads 75.5, 1:15.5 or 0:01:15,5.
fn seconds(text: &str) -> Option<f64> {
    let text = text.trim().replace(',', ".");
    let parts: Vec<_> = text.split(':').collect();
    if parts.len() > 3 {
        return None;
    }
    parts.iter().try_fold(0., |sum, part| {
        let n = part.parse::<f64>().ok().filter(|n| n.is_finite() && *n >= 0.)?;
        Some(sum * 60. + n)
    })
}
/// What the pointer holds: the playhead or one end of a part.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Hold {
    Head,
    Edge(usize, bool),
}
/// The parts of the video that stay, in order and without overlaps.
#[derive(Clone, PartialEq, Debug)]
pub(super) struct Parts {
    list: Vec<[f64; 2]>,
    /// The part that the time fields and "Remove part" act on.
    active: usize,
    at: f64,
    hold: Hold,
}
impl Parts {
    fn new(length: f64) -> Self {
        Self { list: vec![[0., length]], active: 0, at: 0., hold: Hold::Head }
    }
    /// The edge under the pointer, or the playhead. `x` gives the place of a time.
    fn grab(&self, pointer: f32, x: impl Fn(f64) -> f32) -> Hold {
        let mut best = (REACH, Hold::Head);
        for (i, part) in self.list.iter().enumerate() {
            for (end, at) in part.iter().enumerate() {
                let away = (pointer - x(*at)).abs();
                // Two edges can share a place. The side of the pointer decides.
                let inside = (pointer < x(*at)) == (end == 1);
                if away < best.0 || away == best.0 && inside {
                    best = (away, Hold::Edge(i, end == 1));
                }
            }
        }
        best.1
    }
    /// Moves one end and keeps the part inside the video and off its neighbours.
    fn set_edge(&mut self, i: usize, end: bool, at: f64, length: f64) {
        let [from, to] = self.list[i];
        let shortest = SHORTEST.min(length);
        self.list[i] = if end {
            let most = self.list.get(i + 1).map_or(length, |next| next[0]);
            [from, at.clamp((from + shortest).min(most), most)]
        } else {
            let least = if i > 0 { self.list[i - 1][1] } else { 0. };
            [at.clamp(least, (to - shortest).max(least)), to]
        };
        self.active = i;
        // The picture at the very end does not exist, so show the one before it.
        self.at = if end { (self.list[i][1] - 0.05).max(from) } else { self.list[i][0] };
    }
    fn set_head(&mut self, at: f64) {
        self.at = at;
        if let Some(i) = self.list.iter().position(|p| (p[0]..=p[1]).contains(&at)) {
            self.active = i;
        }
    }
    fn can_split(&self) -> bool {
        let [from, to] = self.list[self.active];
        self.list.len() < quant::mega::MOST_PARTS && self.at - from >= SHORTEST && to - self.at >= SHORTEST
    }
    fn split(&mut self) {
        let to = std::mem::replace(&mut self.list[self.active][1], self.at);
        self.active += 1;
        self.list.insert(self.active, [self.at, to]);
    }
    fn remove(&mut self) {
        self.list.remove(self.active);
        self.active = self.active.min(self.list.len() - 1);
        self.at = self.list[self.active][0];
    }
    fn total(&self) -> f64 {
        self.list.iter().map(|p| p[1] - p[0]).sum()
    }
}
/// Formats that can be cut without encoding: the clip keeps the container.
fn copies(ext: &str) -> bool {
    matches!(ext, "mp4" | "mov" | "mkv" | "webm" | "m4v")
}

/// Preview, timeline and output choices. Returns the job option when it can start.
pub(super) fn ui(
    ui: &mut Ui,
    preview: &mut FramePreview,
    path: &Path,
    format: &mut String,
    quality: &mut String,
    height: &mut String,
    en: bool,
) -> Option<String> {
    let ext = extension(path);
    if formats(&ext) != formats("mp4") {
        ui.colored_label(RED, tr(en, "Vyber soubor s videem.", "Choose a video file."));
        return None;
    }
    preview.receive(ui);
    let small = controls::compact(ui);
    let picture = ui
        .allocate_space(vec2(
            ui.available_width(),
            if small { 92. } else { (ui.available_height() - 300.).clamp(135., 360.) },
        ))
        .1;
    let ready = preview.length.is_some();
    let length = preview.length.unwrap_or(SHORTEST);
    let mut parts = preview.parts.take().unwrap_or_else(|| Parts::new(length));

    // The parts that stay are green, with a handle on each side.
    let row = ui.allocate_space(vec2(ui.available_width(), if small { 26. } else { 36. })).1;
    let rail = Rect::from_center_size(row.center(), vec2(row.width() - 16., row.height() - 14.));
    let resp = ui
        .interact(row, ui.id().with("cut"), Sense::click_and_drag())
        .on_hover_cursor(CursorIcon::ResizeHorizontal);
    let x = |at: f64| rail.left() + rail.width() * (at / length) as f32;
    if ready && let Some(p) = resp.interact_pointer_pos() {
        // Decide when the button goes down. A drag starts only some pixels later,
        // and until then the edge used before would jump to the pointer.
        if ui.input(|i| i.pointer.primary_pressed()) {
            parts.hold = parts.grab(p.x, x);
        }
        let at = length * ((p.x - rail.left()) / rail.width()).clamp(0., 1.) as f64;
        match parts.hold {
            Hold::Head => parts.set_head(at.min((length - 0.05).max(0.))),
            // A press alone must not move the edge by the few pixels it was missed by.
            Hold::Edge(i, end) if resp.dragged() => parts.set_edge(i, end, at, length),
            Hold::Edge(i, end) => parts.set_edge(i, end, parts.list[i][usize::from(end)], length),
        }
    }
    let times = ui.allocate_space(vec2(ui.available_width(), if small { 26. } else { 34. })).1;
    let field = vec2(if small { 108. } else { 138. }, times.height());
    for (end, rect, prefix) in [
        (false, Rect::from_min_size(times.min, field), tr(en, "Od ", "From ")),
        (true, Rect::from_min_max(times.max - field, times.max), tr(en, "Do ", "To ")),
    ] {
        let active = parts.active;
        let mut at = parts.list[active][usize::from(end)];
        let edit = ui
            .add_enabled_ui(ready, |ui| {
                controls::place(
                    ui,
                    rect,
                    DragValue::new(&mut at)
                        .range(0.0..=length)
                        .speed(0.02)
                        .prefix(prefix)
                        .custom_formatter(|n, _| clock(n))
                        .custom_parser(seconds),
                )
            })
            .inner;
        if edit.changed() {
            parts.set_edge(active, end, at, length);
        }
    }
    let tools = ui.allocate_space(vec2(ui.available_width(), if small { 28. } else { 36. })).1;
    let width = (tools.width() - 12.) / 3.;
    let changed = parts.list != [[0., length]];
    for (i, (label, on)) in [
        (tr(en, "Rozdělit tady", "Split here"), ready && parts.can_split()),
        (tr(en, "Odebrat část", "Remove part"), ready && parts.list.len() > 1),
        (tr(en, "Začít znovu", "Start over"), ready && changed),
    ]
    .into_iter()
    .enumerate()
    {
        let rect = Rect::from_min_size(tools.min + vec2(i as f32 * (width + 6.), 0.), vec2(width, tools.height()));
        let clicked = ui.add_enabled_ui(on, |ui| controls::choice(ui, rect, label, false).clicked()).inner;
        match i {
            _ if !clicked => {}
            0 => parts.split(),
            1 => parts.remove(),
            _ => parts = Parts::new(length),
        }
    }
    let ink = if ready { green() } else { LINE };
    let p = ui.painter();
    p.rect_filled(rail, 5, LINE);
    for (i, [from, to]) in parts.list.iter().enumerate() {
        let on = ready && i == parts.active;
        let fill = if on || parts.list.len() == 1 { ink } else { ink.gamma_multiply(0.45) };
        p.rect_filled(rail.with_min_x(x(*from)).with_max_x(x(*to)), 5, fill);
        // Each handle stands inside its part, so the two at a split stay apart.
        for left in [x(*from), (x(*to) - 6.).max(x(*from))] {
            let handle = Rect::from_min_size(pos2(left, row.top() + 3.), vec2(6., row.height() - 6.));
            p.rect(handle, 3, if on { TEXT } else { MUTED }, Stroke::new(1.0_f32, BG), StrokeKind::Outside);
        }
    }
    if ready {
        p.vline(x(parts.at), row.y_range(), Stroke::new(3.0_f32, BG));
        p.vline(x(parts.at), row.y_range(), Stroke::new(1.5_f32, RED));
        let mut text = format!("{} {}", tr(en, "Délka", "Length"), clock(parts.total()));
        if parts.list.len() > 1 {
            text = format!("{} {} · {text}", parts.list.len(), tr(en, "části", "parts"));
        }
        p.text(times.center(), Align2::CENTER_CENTER, text, controls::font(if small { 12. } else { 13. }, false), MUTED);
    }
    preview.show(ui, path, picture, (parts.at * 100.).round() as u64, en);
    let kept: Vec<_> = parts.list.iter().map(|[from, to]| format!("{from:.2}-{to:.2}")).collect();
    if ready {
        preview.parts = Some(parts);
    }

    let mut list = Vec::new();
    if copies(&ext) {
        list.push(("copy".to_owned(), tr(en, "Původní, bez převodu", "Original, no conversion").to_owned()));
    }
    list.extend(quant::mega::VIDEO_FORMATS.iter().map(|f| (f.to_string(), f.to_uppercase())));
    if !list.iter().any(|(key, _)| key == format) {
        *format = "mp4".into();
    }
    if format == "copy" {
        choose(ui, "cut-format", tr(en, "Formát", "Format"), format, &list);
        controls::hint(
            ui,
            tr(
                en,
                "Hotovo hned a beze ztráty kvality. Každá část může začít až o pár sekund dřív.",
                "Done at once with no quality loss. Each part can start up to a few seconds earlier.",
            ),
        );
    } else {
        if height.is_empty() {
            *height = "0".into();
        }
        if quality.is_empty() {
            *quality = "normal".into();
        }
        let sizes: Vec<_> = std::iter::once(("0".into(), tr(en, "Původní", "Original").into()))
            .chain(quant::mega::HEIGHTS.iter().map(|h| (h.to_string(), format!("{h}p"))))
            .collect();
        let levels = [
            ("normal".into(), tr(en, "Běžná", "Normal").into()),
            ("small".into(), tr(en, "Malý soubor", "Small file").into()),
            ("high".into(), tr(en, "Vysoká", "High").into()),
        ];
        // A GIF gets its size from the quality.
        let sized = format != "gif";
        ui.columns(if sized { 3 } else { 2 }, |cell| {
            choose(&mut cell[0], "cut-format", tr(en, "Formát", "Format"), format, &list);
            if sized {
                choose(&mut cell[1], "cut-height", tr(en, "Rozlišení", "Resolution"), height, &sizes);
            }
            let last = cell.len() - 1;
            choose(&mut cell[last], "cut-quality", tr(en, "Kvalita", "Quality"), quality, &levels);
        });
    }
    let size = if matches!(format.as_str(), "copy" | "gif") { "0" } else { height.as_str() };
    ready.then(|| format!("{format}:{quality}:{}:{size}", kept.join(",")))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn times_read_back_as_shown() {
        for at in [0., 1.5, 62.25, 3723.45] {
            assert_eq!(seconds(&clock(at)), Some(at));
        }
        assert_eq!(seconds("1:15,5"), Some(75.5));
        for wrong in ["", "a", "1:-2", "1:2:3:4", "inf"] {
            assert_eq!(seconds(wrong), None, "{wrong}");
        }
    }
    #[test]
    fn edges_stay_inside_and_off_their_neighbours() {
        let edge = |list: &[[f64; 2]], i, end, at, length| {
            let mut p = Parts { list: list.to_vec(), ..Parts::new(length) };
            p.set_edge(i, end, at, length);
            p.list[i]
        };
        assert_eq!(edge(&[[2., 8.]], 0, false, 20., 10.), [8. - SHORTEST, 8.]);
        assert_eq!(edge(&[[2., 8.]], 0, true, 0., 10.), [2., 2. + SHORTEST]);
        assert_eq!(edge(&[[2., 8.]], 0, true, 99., 10.), [2., 10.]);
        assert_eq!(edge(&[[2., 8.]], 0, false, -1., 10.), [0., 8.]);
        assert_eq!(edge(&[[0., 0.04]], 0, true, 9., 0.04), [0., 0.04]);
        assert_eq!(edge(&[[0., 2.], [4., 6.]], 0, true, 5., 10.), [0., 4.]);
        assert_eq!(edge(&[[0., 2.], [4., 6.]], 1, false, 1., 10.), [2., 6.]);
    }
    #[test]
    fn the_nearest_edge_is_grabbed() {
        let mut p = Parts::new(10.);
        let x = |at: f64| at as f32 * 50.;
        // Both ends of a fresh video can be taken at once.
        assert_eq!(p.grab(500., x), Hold::Edge(0, true));
        assert_eq!(p.grab(0., x), Hold::Edge(0, false));
        assert_eq!(p.grab(250., x), Hold::Head);
        p.set_head(5.);
        p.split();
        assert_eq!(p.list, [[0., 5.], [5., 10.]]);
        assert_eq!((p.grab(249., x), p.grab(251., x)), (Hold::Edge(0, true), Hold::Edge(1, false)));
    }
    #[test]
    fn a_middle_part_can_be_removed() {
        let mut p = Parts::new(9.);
        assert!(!p.can_split());
        for at in [3., 6.] {
            p.set_head(at + 0.);
            p.active = p.list.len() - 1;
            assert!(p.can_split());
            p.split();
        }
        p.set_head(4.);
        p.remove();
        assert_eq!(p.list, [[0., 3.], [6., 9.]]);
        assert_eq!(p.total(), 6.);
    }
}
