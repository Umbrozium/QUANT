include!(concat!(env!("OUT_DIR"), "/converter.rs"));

/// Output options for the desktop converter. Video can contain audio, images
/// and subtitles. Preserve the existing all-formats default before selection.
pub fn formats(ext: &str) -> &'static str {
    if IMAGE_INPUT.contains(&ext) {
        IMAGE_CHOICES
    } else if AUDIO_INPUT.contains(&ext) {
        AUDIO_CHOICES
    } else if SUBS_INPUT.contains(&ext) {
        SUBS_CHOICES
    } else {
        ALL_CHOICES
    }
}

/// Video inputs support every group. The remaining output groups are
/// disjoint (checked in build.rs), so a batch can narrow at most once.
pub fn shared_formats(files: &[PathBuf]) -> &'static str {
    let mut common = ALL_CHOICES;
    for path in files {
        let ext = path.extension().unwrap_or_default().to_string_lossy().to_lowercase();
        let allowed = formats(&ext);
        if allowed == ALL_CHOICES {
            continue;
        }
        if common != ALL_CHOICES && common != allowed {
            return "";
        }
        common = allowed;
    }
    common
}

#[cfg(target_os = "macos")]
use crate::engine::mac_media;
use crate::engine::{Job, Result, err, run, tool};
use std::{
    fs,
    io::{Seek, Write},
    path::{Path, PathBuf},
    process::Command,
    sync::atomic::AtomicBool,
};

#[cfg(not(windows))]
const OLD_FFMPEG: &str = "AVIF: FFmpeg 5.1+";
/// The system FFmpeg may be older than its AVIF support.
#[cfg(not(windows))]
fn has_avif() -> bool {
    crate::engine::hidden(Command::new(tool("ffmpeg.exe")))
        .args(["-hide_banner", "-h", "muxer=avif"])
        .output()
        .is_ok_and(|o| String::from_utf8_lossy(&o.stdout).contains("Muxer avif"))
}

/// Video formats offered by the cutter.
pub const VIDEO_FORMATS: &[&str] = VIDEO;
/// Resolutions offered by the cutter. They count the shorter side, so 1080p
/// also fits a portrait video.
pub const HEIGHTS: [u32; 6] = [2160, 1440, 1080, 720, 480, 360];
/// Each part is one more input for FFmpeg.
pub const MOST_PARTS: usize = 40;
struct Cut {
    parts: Vec<[f64; 2]>,
    height: u32,
    sound: bool,
    /// Set when a part holds a still picture, see `still_rate`.
    rate: Option<String>,
}
/// What ffprobe prints about a file, one value set per line.
fn probe_lines(file: &Path, what: &[&str]) -> Vec<String> {
    let out = crate::engine::hidden(Command::new(tool("ffprobe.exe")))
        .args(["-v", "error", "-protocol_whitelist", "file,pipe", "-of", "csv"])
        .args(what)
        .arg(file)
        .output();
    out.map(|o| String::from_utf8_lossy(&o.stdout).lines().map(str::to_owned).collect())
        .unwrap_or_default()
}
/// How long the picture and sound of a copied part last. A subtitle can reach
/// far past the cut, and joining by the file length would freeze the picture.
fn picture_and_sound_length(file: &Path) -> Option<f64> {
    // Seeking past the end reads only the last packets.
    let lines = probe_lines(file, &["-read_intervals", "999999", "-show_entries",
        "packet=codec_type,pts_time,duration_time:format=start_time,duration"]);
    let (mut end, mut start, mut whole) = (None::<f64>, 0., f64::MAX);
    for line in &lines {
        let field: Vec<_> = line.split(',').collect();
        let number = |i: usize| field.get(i).and_then(|v| v.parse::<f64>().ok());
        match field[..] {
            ["packet", "video" | "audio", ..] => {
                if let Some(at) = number(2) {
                    end = Some(end.unwrap_or(0.).max(at + number(3).unwrap_or(0.)));
                }
            }
            ["format", ..] => (start, whole) = (number(1).unwrap_or(0.), number(2).unwrap_or(f64::MAX)),
            _ => {}
        }
    }
    // Packets past the cut can be in the file without being shown.
    end.map(|end| (end - start).min(whole))
}
/// The frame rate to rebuild a still picture with, when a part has one. Screen
/// recordings can keep it as one long frame, which a cut inside it would miss.
/// The file's header does not tell reliably, so the frame times are read.
fn still_rate(src: &Path, parts: &[[f64; 2]]) -> Option<String> {
    let head = probe_lines(src, &["-select_streams", "V:0", "-show_entries", "stream=r_frame_rate:format=start_time"]);
    let field = |section: &str| head.iter().find_map(|line| line.strip_prefix(section)?.split(',').nth(1));
    let first: f64 = field("format").and_then(|v| v.parse().ok()).unwrap_or(0.);
    let still = parts.iter().any(|&[start, end]| {
        let interval = format!("{:.3}%{:.3}", first + start, first + end);
        let mut times: Vec<f64> = probe_lines(src, &["-select_streams", "V:0", "-read_intervals", &interval, "-show_entries", "packet=pts_time"])
            .iter()
            .filter_map(|line| line.split(',').nth(1)?.parse::<f64>().ok())
            .map(|at| at - first)
            .filter(|at| *at > start && *at < end)
            .collect();
        times.sort_by(f64::total_cmp);
        times.push(end);
        let long = ((end - start) / 2.).min(0.5);
        times.iter().scan(start, |last, &at| Some(at - std::mem::replace(last, at))).any(|gap| gap > long)
    });
    still.then(|| {
        let rate = field("stream").and_then(|v| v.split_once('/'));
        let rate = rate.and_then(|(n, d)| Some(n.parse::<f64>().ok()? / d.parse::<f64>().ok()?));
        format!("{:.3}", rate.filter(|r| r.is_finite()).unwrap_or(30.).clamp(30., 60.))
    })
}
/// Saves parts of a video as one clip. The option is
/// format:quality:start-end,start-end:height, with times in seconds and height 0
/// for the original size.
pub fn cut(job: &Job, dir: &Path, stem: &str, cancel: &AtomicBool) -> Result<PathBuf> {
    let [ext, preset, parts, height] = job.option.split(':').collect::<Vec<_>>()[..] else {
        return Err("Neplatná volba.".into());
    };
    let time = |s: &str| s.parse::<f64>().ok().filter(|n| (0.0..=86400.0).contains(n));
    let parts: Option<Vec<_>> = parts
        .split(',')
        .map(|part| {
            let (start, end) = part.split_once('-')?;
            let part = [time(start)?, time(end)?];
            (part[1] - part[0] >= 0.01).then_some(part)
        })
        .collect();
    let Some(parts) = parts.filter(|p| p.len() <= MOST_PARTS) else {
        return Err("Neplatná volba.".into());
    };
    let height = height.parse().unwrap_or(1);
    if height != 0 && !HEIGHTS.contains(&height) {
        return Err("Neplatná volba.".into());
    }
    let src = Path::new(&job.source);
    // Copying past the end would leave an empty file without an error.
    let (length, sound) = crate::workshop::probe(src, dir, cancel)?;
    if parts.iter().any(|part| part[0] >= length) {
        return Err("Čas je za koncem videa. Zvol dřívější snímek.".into());
    }
    if ext == "copy" {
        let kind = src.extension().unwrap_or_default().to_string_lossy().to_lowercase();
        let dest = dir.join(format!("{stem} - cut.{kind}"));
        // Embedded subtitle fonts need their name and type, or the file cannot
        // be written. FFmpeg rejects the option when there are none.
        let fonts = !probe_lines(src, &["-select_streams", "t", "-show_entries", "stream=index"]).is_empty();
        let save = |[start, end]: [f64; 2], file: &Path| {
            let mut c = crate::engine::copy_interval(src, start, end);
            // Timed data and chapters would keep the length of the original.
            c.args(["-map", "-0:d?", "-abort_on", "empty_output"])
                .args(crate::engine::OMIT_SOURCE_TAGS);
            if fonts {
                c.args(["-map_metadata:s:t", "0:s:t"]);
            }
            c.arg(file);
            run(c, dir, cancel)
        };
        if let [part] = parts[..] {
            save(part, &dest)?;
            return Ok(dest);
        }
        let folder = tempfile::tempdir_in(dir).map_err(err)?;
        let mut list = String::new();
        for (i, part) in parts.into_iter().enumerate() {
            let name = format!("{i}.{kind}");
            let file = folder.path().join(&name);
            save(part, &file)?;
            list += &format!("file '{name}'\n");
            if let Some(length) = picture_and_sound_length(&file) {
                list += &format!("duration {length:.3}\n");
            }
        }
        let list_file = folder.path().join("list.txt");
        fs::write(&list_file, list).map_err(err)?;
        let mut c = Command::new(tool("ffmpeg.exe"));
        c.args(["-nostdin", "-hide_banner", "-v", "error", "-n", "-protocol_whitelist", "file,pipe"])
            .args(["-f", "concat", "-i"])
            .arg(&list_file)
            .args(["-map", "0", "-c", "copy", "-abort_on", "empty_output"])
            .arg(&dest);
        run(c, dir, cancel)?;
        return Ok(dest);
    }
    if !VIDEO.contains(&ext) {
        return Err("Neplatný formát.".into());
    }
    let rate = still_rate(src, &parts);
    render(job, ext, preset, Some(Cut { parts, height, sound, rate }), dir, stem, cancel)
}

pub fn convert(job: &Job, dir: &Path, stem: &str, cancel: &AtomicBool) -> Result<PathBuf> {
    let (ext, preset) = job.option.split_once(':').ok_or("Neplatná volba.")?;
    render(job, ext, preset, None, dir, stem, cancel)
}

/// Filter that plays the inputs one after another as [v] and, with sound, [a].
fn join(parts: &[[f64; 2]], sound: bool, rate: Option<&str>) -> String {
    let mut chains = String::new();
    let mut order = String::new();
    for (i, [start, end]) in parts.iter().enumerate() {
        // With a still picture the input starts before the part. Take the picture
        // shown at the start, repeat the last one to the end and cut both there.
        let (picture, audio) = match rate {
            Some(rate) => {
                let length = end - start;
                (
                    format!("fps={rate}:start_time=0,tpad=stop_mode=clone:stop_duration={length:.3},trim=end={length:.3}"),
                    format!("atrim=start=0:end={length:.3},"),
                )
            }
            // A part can start inside a held frame, see the note on `filter` below.
            None => ("setpts='if(eq(N,0),0,PTS)'".into(), String::new()),
        };
        chains += &format!("[{i}:V:0]{picture},setsar=1[v{i}];");
        order += &format!("[v{i}]");
        if sound {
            chains += &format!("[{i}:a:0]{audio}aresample=48000,aformat=channel_layouts=stereo[a{i}];");
            order += &format!("[a{i}]");
        }
    }
    let tail = if sound { "a=1[v][a]" } else { "a=0[v]" };
    format!("{chains}{order}concat=n={}:v=1:{tail}", parts.len())
}
fn render(
    job: &Job,
    ext: &str,
    preset: &str,
    cut: Option<Cut>,
    dir: &Path,
    stem: &str,
    cancel: &AtomicBool,
) -> Result<PathBuf> {
    let q = match preset {
        "small" => 0,
        "normal" => 1,
        "high" => 2,
        _ => return Err("Neplatná volba.".into()),
    };
    let src = Path::new(&job.source);
    let suffix = src
        .extension()
        .unwrap_or_default()
        .to_string_lossy()
        .to_ascii_lowercase();
    if !INPUT.contains(&suffix.as_str())
        || ![VIDEO, AUDIO, IMAGE, SUBS].iter().any(|a| a.contains(&ext))
    {
        return Err("Neplatný formát.".into());
    }
    #[cfg(target_os = "macos")]
    let decoded = (suffix == "avif")
        .then(|| mac_media::decode_avif(src, dir, cancel))
        .transpose()?;
    #[cfg(target_os = "macos")]
    let src = decoded.as_deref().unwrap_or(src);
    let tag = if cut.is_some() { "cut" } else { "QUANT" };
    let dest = dir.join(format!("{stem} - {tag}.{ext}"));
    let mut c = Command::new(tool("ffmpeg.exe"));
    #[cfg(target_os = "macos")]
    c.args(["-abort_on", "empty_output"]);
    c.args([
        "-nostdin",
        "-hide_banner",
        "-v",
        "error",
        "-n",
        "-protocol_whitelist",
        "file,pipe",
        "-threads",
        "4",
    ]);
    let parts = cut.as_ref().map_or(&[][..], |cut| &cut.parts);
    if cut.is_some() {
        c.args(["-abort_on", "empty_output"]);
    }
    let rate = cut.as_ref().and_then(|cut| cut.rate.as_deref());
    for i in 0..parts.len().max(1) {
        if let Some([start, end]) = parts.get(i) {
            // FFmpeg's own end would count from the earlier first frame.
            if rate.is_some() {
                c.args(["-noaccurate_seek", "-ss", &format!("{start:.3}")]);
            } else {
                c.args(["-ss", &format!("{start:.3}"), "-to", &format!("{end:.3}")]);
            }
        }
        c.args(crate::engine::media_input_options(src)).arg("-i").arg(src);
    }
    // Several parts are joined first, then they go the way of a single video.
    let sound = cut.as_ref().is_some_and(|cut| cut.sound && ext != "gif");
    let joined = (parts.len() > 1 || rate.is_some()).then(|| join(parts, sound, rate));
    c.args(crate::engine::OMIT_SOURCE_TAGS).args(["-threads", "4"]);
    let rate = ["96k", "192k", "256k"][q];
    if SUBS.contains(&ext) {
        // SRT, WebVTT and ASS select the first text subtitle automatically.
        // An explicit map or subtitle encoder can pick a bitmap track instead.
        c.args(["-vn", "-an"]);
    } else if AUDIO.contains(&ext) {
        let codec = match ext {
            "mp3" => "libmp3lame",
            "wav" | "caf" => "pcm_s16le",
            "flac" => "flac",
            "m4a" | "aac" => "aac",
            "opus" => "libopus",
            #[cfg(target_os = "macos")]
            "ogg" if !mac_media::has_encoder("libvorbis") => "vorbis",
            "ogg" => "libvorbis",
            "aiff" => "pcm_s16be",
            "wma" => "wmav2",
            "ac3" => "ac3",
            _ => unreachable!(),
        };
        c.args(["-map", "0:a:0", "-vn", "-c:a", codec]);
        if !matches!(ext, "wav" | "caf" | "flac" | "aiff") {
            c.args(["-ac", "2", "-ar", "48000"]);
            if ext == "ogg" {
                if codec == "vorbis" {
                    c.args(["-strict", "experimental"]);
                }
                c.args(["-q:a", ["2", "5", "8"][q]]);
            } else if ext == "wma" {
                c.args(["-b:a", ["64k", "128k", "192k"][q]]);
            } else {
                c.args(["-b:a", rate]);
            }
        }
    } else if IMAGE.contains(&ext) {
        c.args(["-map", "0:v:0", "-an", "-frames:v", "1"]);
        match ext {
            "ico" => {
                c.args(["-vf","scale=256:256:force_original_aspect_ratio=decrease,format=rgba,pad=256:256:(ow-iw)/2:(oh-ih)/2:color=black@0","-c:v","png","-f","ico"]);
            }
            #[cfg(target_os = "macos")]
            "avif" if mac_media::needs_imageio(src) => {
                mac_media::imageio_avif(c, dir, &dest, q, cancel)?;
                return Ok(dest);
            }
            #[cfg(target_os = "macos")]
            "avif" if !mac_media::has_encoder("libaom-av1") => {
                c.args([
                    "-c:v", "libsvtav1", "-pix_fmt", "yuv420p",
                    "-preset", "8", "-crf", ["38", "26", "15"][q],
                ]);
            }
            "avif" => {
                #[cfg(not(windows))]
                if !has_avif() {
                    return Err(OLD_FFMPEG.into());
                }
                c.args([
                    "-c:v",
                    "libaom-av1",
                    "-still-picture",
                    "1",
                    "-cpu-used",
                    "6",
                    "-crf",
                    ["38", "26", "15"][q],
                ]);
            }
            "jpg" | "pdf" => {
                // JPEG has no transparency, it would turn black.
                c.args([
                    "-vf",
                    "format=rgba,split[a][b];[a]lutrgb=r=255:g=255:b=255:a=255[white];[white][b]overlay=format=rgb",
                    "-c:v",
                    "mjpeg",
                    "-q:v",
                    ["10", "4", "2"][q],
                    "-pix_fmt",
                    "yuvj444p",
                    "-f",
                    "image2",
                    "-update",
                    "1",
                ]);
            }
            #[cfg(target_os = "macos")]
            "webp" if !mac_media::has_encoder("libwebp") => {
                mac_media::lossless_webp(c, dir, &dest, cancel)?;
                return Ok(dest);
            }
            "webp" => {
                c.args(["-c:v", "libwebp", "-quality", ["55", "82", "95"][q]]);
                // A percent pattern in the destination can select a numbered
                // image sequence. This job always writes one literal file.
                c.args(["-f", "image2", "-update", "1"]);
            }
            _ => {
                c.args(["-f", "image2", "-update", "1"]);
            }
        }
    } else if ext == "gif" {
        let (fps, width) = [(10, 480), (15, 720), (20, 960)][q];
        let scale = crate::engine::gif_scale(width);
        let vf = format!("fps={fps},{scale},split[a][b];[a]palettegen=stats_mode=single[p];[b][p]paletteuse=new=1");
        match joined {
            Some(join) => c.args(["-filter_complex", &format!("{join};[v]{vf}[out]"), "-map", "[out]"]),
            None => c.args(["-map", "0:V:0", "-an", "-vf", &vf]),
        };
        c.args(["-loop", "0"]);
    } else {
        let pad = if ext == "mpg" {
            // MPEG-2 also refuses a side that is a multiple of 4096, such as 4K cinema.
            "pad='ceil(iw/2)*2+2*not(mod(ceil(iw/2)*2,4096))':'ceil(ih/2)*2+2*not(mod(ceil(ih/2)*2,4096))'"
        } else {
            "pad=ceil(iw/2)*2:ceil(ih/2)*2"
        };
        #[cfg(target_os = "macos")]
        let cfr;
        // MPEG-TS cannot signal a long final held frame. Repeat it through
        // its original end time while leaving constant-rate inputs alone.
        #[cfg(target_os = "macos")]
        let pad = if matches!(ext, "ts" | "mts") && mac_media::variable_rate(src, dir, cancel)? {
            cfr = format!("{},{pad}", crate::extras::source_fps(1));
            cfr.as_str()
        } else {
            pad
        };
        // A cut can start inside a frame that stays on screen for long. Show
        // the first picture from the start, or the clip would open with a gap.
        let filter = match &cut {
            Some(Cut { height: 0, .. }) => format!("setpts='if(eq(N,0),0,PTS)',{pad}"),
            Some(Cut { height: h, .. }) => format!(
                "setpts='if(eq(N,0),0,PTS)',scale='if(gt(iw,ih),-2,{h})':'if(gt(iw,ih),{h},-2)',{pad}"
            ),
            None => pad.into(),
        };
        if let Some(join) = joined {
            c.args(["-filter_complex", &format!("{join};[v]{filter}[out]"), "-map", "[out]"]);
            if join.contains("[a]") {
                c.args(["-map", "[a]"]);
            }
        } else {
            c.args(["-map", "0:V:0", "-map", "0:a:0?", "-vf", &filter]);
        }
        c.args(["-pix_fmt", "yuv420p"]);
        match ext {
            "webm" => {
                c.args([
                    "-c:v",
                    "libvpx-vp9",
                    "-b:v",
                    "0",
                    "-crf",
                    ["39", "31", "23"][q],
                    "-row-mt",
                    "1",
                    "-cpu-used",
                    "5",
                    "-c:a",
                    "libopus",
                ]);
            }
            #[cfg(target_os = "macos")]
            "ogv" if !mac_media::has_encoder("libtheora") || !mac_media::has_encoder("libvorbis") => {
                // VP8 and Opus both have standard Ogg stream mappings.
                c.args([
                    "-c:v", "libvpx", "-crf", ["30", "18", "8"][q],
                    "-b:v", ["1M", "3M", "8M"][q], "-cpu-used", "5",
                    "-c:a", "libopus", "-b:a", rate, "-ac", "2", "-ar", "48000",
                ]);
            }
            "ogv" => {
                c.args([
                    "-c:v",
                    "libtheora",
                    "-q:v",
                    ["4", "7", "9"][q],
                    "-c:a",
                    "libvorbis",
                    "-q:a",
                    "5",
                ]);
            }
            // Windows Media for older PCs and presentations.
            "wmv" => {
                c.args([
                    "-c:v", "wmv2", "-q:v", ["9", "5", "2"][q],
                    "-c:a", "wmav2",
                ]);
            }
            // MPEG-2 for DVD players and TVs. FFmpeg picks the nearest allowed frame rate.
            "mpg" => {
                c.args([
                    "-c:v", "mpeg2video", "-q:v", ["9", "5", "2"][q],
                    "-c:a", "mp2",
                ]);
            }
            "avi" => {
                c.args([
                    "-c:v",
                    "mpeg4",
                    "-q:v",
                    ["9", "5", "2"][q],
                    "-c:a",
                    "libmp3lame",
                ]);
            }
            _ => {
                c.args([
                    "-c:v",
                    "libx264",
                    "-preset",
                    "veryfast",
                    "-crf",
                    ["28", "21", "16"][q],
                    "-c:a",
                    "aac",
                ]);
                #[cfg(target_os = "macos")]
                if matches!(ext, "mp4" | "mov" | "m4v" | "flv") {
                    mac_media::preserve_vfr(&mut c, src, dir, cancel)?;
                }
                if matches!(ext, "mp4" | "mov" | "m4v") {
                    c.args(["-movflags", "+faststart"]);
                }
                if ext == "m4v" {
                    c.args(["-f", "mp4"]);
                }
            }
        }
        if ext != "ogv" {
            c.args(["-b:a", rate, "-ac", "2", "-ar", "48000"]);
        }
    }
    let temp = dir.join("page.jpg");
    c.arg(if ext == "pdf" { &temp } else { &dest });
    run(c, dir, cancel)?;
    if ext == "pdf" {
        pdf(&[temp], &dest, "a4", "auto", cancel).map_err(err)?;
    }
    Ok(dest)
}

/// Stage every input before publishing so a failed page cannot leave a partial PDF.
pub fn images_to_pdf(
    sources: &[String], quality: &str, paper: &str, orientation: &str,
    output: &Path, cancel: &AtomicBool,
) -> Result<PathBuf> {
    let first = sources.first().ok_or("paper-wrong")?;
    let docs = output.join(crate::engine::subfolder("image.pdf"));
    fs::create_dir_all(&docs).map_err(err)?;
    let temp = tempfile::tempdir_in(&docs).map_err(err)?;
    let mut pages = Vec::new();
    for (i, source) in sources.iter().enumerate() {
        crate::engine::check(cancel)?;
        let path = Path::new(source);
        if !path.is_absolute() || !path.is_file() {
            return Err("paper-wrong".into());
        }
        let job = Job { kind: "mega".into(), source: source.clone(), option: format!("jpg:{quality}") };
        pages.push(convert(&job, temp.path(), &i.to_string(), cancel)?);
    }
    let stem: String = Path::new(first).file_stem().unwrap_or_default()
        .to_string_lossy().chars().take(80).collect();
    let dest = temp.path().join(format!("{stem} - QUANT.pdf"));
    pdf(&pages, &dest, paper, orientation, cancel).map_err(err)?;
    crate::engine::check(cancel)?;
    crate::engine::publish(&dest, &docs)
}

fn pdf(pages: &[PathBuf], dest: &Path, paper: &str, orientation: &str, cancel: &AtomicBool) -> std::io::Result<()> {
    let mut out = fs::File::create_new(dest)?;
    out.write_all(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")?;
    let mut offsets = Vec::new();
    let mut object = |out: &mut fs::File, body: &str| -> std::io::Result<()> {
        offsets.push(out.stream_position()?);
        writeln!(out, "{} 0 obj\n{body}", offsets.len())
    };
    object(&mut out, "<< /Type /Catalog /Pages 2 0 R >>\nendobj")?;
    let kids = (0..pages.len()).map(|i| format!("{} 0 R", 3 + 3*i)).collect::<Vec<_>>().join(" ");
    object(&mut out, &format!("<< /Type /Pages /Count {} /Kids [{kids}] >>\nendobj", pages.len()))?;
    for (i, jpg) in pages.iter().enumerate() {
        if cancel.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(std::io::Error::other("Zrušeno"));
        }
        let (w, h) = image::image_dimensions(jpg).map_err(std::io::Error::other)?;
        let (mut pw, mut ph) = match paper {
            "letter" => (612., 792.),
            "image" => {
                // One point per pixel, capped at the PDF 1.4 maximum page dimension.
                let k = (14400. / f64::from(w.max(h))).min(1.);
                (f64::from(w.min(h)) * k, f64::from(w.max(h)) * k)
            }
            _ => (595., 842.),
        };
        if orientation == "landscape" || (orientation == "auto" && w > h) {
            std::mem::swap(&mut pw, &mut ph);
        }
        let scale = (pw / f64::from(w)).min(ph / f64::from(h));
        let (x, y) = (f64::from(w) * scale, f64::from(h) * scale);
        let ops = format!("q {x:.4} 0 0 {y:.4} {:.4} {:.4} cm /Photo Do Q\n", (pw - x)/2., (ph - y)/2.);
        let content = 4 + 3*i;
        let photo = content + 1;
        object(&mut out, &format!("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {pw} {ph}] /Resources << /XObject << /Photo {photo} 0 R >> >> /Contents {content} 0 R >>\nendobj"))?;
        object(&mut out, &format!("<< /Length {} >>\nstream\n{ops}endstream\nendobj", ops.len()))?;
        let mut data = fs::File::open(jpg)?;
        object(&mut out, &format!("<< /Type /XObject /Subtype /Image /Width {w} /Height {h} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length {} >>\nstream", data.metadata()?.len()))?;
        std::io::copy(&mut data, &mut out)?;
        writeln!(out, "\nendstream\nendobj")?;
    }
    let start = out.stream_position()?;
    let count = offsets.len() + 1;
    writeln!(out, "xref\n0 {count}\n0000000000 65535 f ")?;
    for pos in offsets {
        writeln!(out, "{pos:010} 00000 n ")?;
    }
    writeln!(out, "trailer\n<< /Size {count} /Root 1 0 R >>\nstartxref\n{start}\n%%EOF")
}

#[test]
fn combined_pdf_page_order_and_no_overwrite() {
    let dir = tempfile::tempdir().unwrap();
    let mut inputs = vec![];
    for (name, w, h) in [("first", 64, 32), ("second", 48, 96)] {
        let path = dir.path().join(format!("{name}.png"));
        image::RgbImage::new(w, h).save(&path).unwrap();
        inputs.push(path.display().to_string());
    }
    let stop = AtomicBool::new(false);
    let export = || images_to_pdf(&inputs, "normal", "letter", "auto", dir.path(), &stop).unwrap();
    let first = export();
    assert_ne!(first, export());
    let bytes = fs::read(&first).unwrap();
    let text = String::from_utf8_lossy(&bytes);
    assert!(text.contains("/Count 2 /Kids [3 0 R 6 0 R]"));
    assert!(text.find("/MediaBox [0 0 792 612]").unwrap() < text.find("/MediaBox [0 0 612 792]").unwrap());
    #[cfg(windows)]
    {
        let pages = crate::engine::process_many(Job {
            kind: "paper".into(), source: first.display().to_string(), option: "pdf-png".into()
        }, dir.path(), &stop).unwrap();
        assert_eq!(pages.len(), 2);
        let (w, h) = image::image_dimensions(&pages[0]).unwrap();
        assert!(w > h);
    }
    stop.store(true, std::sync::atomic::Ordering::SeqCst);
    assert!(images_to_pdf(&inputs, "normal", "a4", "auto", dir.path(), &stop).is_err());
    assert_eq!(fs::read_dir(dir.path().join("Documents")).unwrap().count(), 2);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::{hidden, process};
    #[test]
    fn converter_choices_match_the_engine() {
        let all: Vec<_> = [VIDEO, AUDIO, IMAGE, SUBS].concat();
        for ext in INPUT {
            let expected = if IMAGE_INPUT.contains(ext) {
                IMAGE
            } else if AUDIO_INPUT.contains(ext) {
                AUDIO
            } else if SUBS_INPUT.contains(ext) {
                SUBS
            } else {
                &all[..]
            };
            assert_eq!(formats(ext).split_whitespace().collect::<Vec<_>>(), expected);
            for other in INPUT {
                let pair = [PathBuf::from(format!("a.{}", ext.to_ascii_uppercase())),
                            PathBuf::from(format!("b.{other}"))];
                let expected_pair: Vec<_> = expected.iter().copied()
                    .filter(|f| formats(other).split_whitespace().any(|o| o == *f))
                    .collect();
                assert_eq!(shared_formats(&pair).split_whitespace().collect::<Vec<_>>(),
                           expected_pair, "{ext} with {other}");
            }
        }
        assert_eq!(shared_formats(&[]), formats(""));
        assert_eq!(formats(""), formats("mp4"));
        assert_eq!(formats("jpeg"), formats("png"));
        assert_eq!(formats("aif"), formats("flac"));
        assert_eq!(formats("ssa"), formats("srt"));
    }

    #[test]
    fn the_library_shows_every_converted_file() {
        use crate::engine::{library, open_picture};
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("in").join("photo.png");
        fs::create_dir(src.parent().unwrap()).unwrap();
        image::RgbImage::from_pixel(64, 48, image::Rgb([27, 102, 211]))
            .save(&src)
            .unwrap();
        for (kind, list) in [("video", VIDEO), ("audio", AUDIO), ("image", IMAGE)] {
            for ext in list.iter().filter(|e| **e != "pdf") {
                let file = d.path().join(format!("photo - QUANT.{ext}"));
                if kind == "image" {
                    let job = Job {
                        kind: "mega".into(),
                        source: src.to_string_lossy().into(),
                        option: format!("{ext}:high"),
                    };
                    let made = convert(&job, d.path(), "photo", &AtomicBool::new(false));
                    #[cfg(not(windows))]
                    if made.as_ref().is_err_and(|e| e == OLD_FFMPEG) && !has_avif() {
                        continue;
                    }
                    made.unwrap();
                    let img = open_picture(&file).expect(ext).to_rgb8();
                    let mid = img.get_pixel(img.width() / 2, img.height() / 2).0;
                    assert!(mid[2] > 180 && mid[0] < 60, "{ext} {mid:?}");
                } else {
                    fs::write(&file, b"x").unwrap();
                }
                let shown = library(d.path()).pop().expect(ext);
                assert_eq!(shown.kind, if *ext == "gif" { "image" } else { kind }, "{ext}");
                fs::remove_file(file).unwrap();
            }
        }
    }
    #[test]
    fn transparent_picture_gets_a_white_background() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("logo.png");
        image::RgbaImage::from_fn(64, 64, |x, _| {
            image::Rgba(if x < 32 { [255, 0, 0, 255] } else { [0; 4] })
        })
        .save(&src)
        .unwrap();
        let job = Job {
            kind: "mega".into(),
            source: src.to_string_lossy().into(),
            option: "jpg:high".into(),
        };
        let file = convert(&job, d.path(), "logo", &AtomicBool::new(false)).unwrap();
        let img = image::open(file).unwrap().to_rgb8();
        assert!(img.get_pixel(56, 32).0.iter().all(|v| *v > 250));
        let red = img.get_pixel(8, 32).0;
        assert!(red[0] > 240 && red[1] < 15, "{red:?}");
    }
    /// Cuts a video with a red, a green and a blue second and checks what is left.
    #[test]
    #[cfg_attr(not(windows), ignore = "Only Windows has the cutter, and older FFmpeg reads a GIF differently")]
    fn cut_keeps_the_chosen_part() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path();
        let src = dir.join("Dovolená & 100%.mp4");
        let made = hidden(Command::new(tool("ffmpeg.exe")))
            .args(["-v", "error", "-f", "lavfi", "-i", "color=red:s=320x180:r=25:d=1,format=yuv420p[a];color=lime:s=320x180:r=25:d=1,format=yuv420p[b];color=blue:s=320x180:r=25:d=1,format=yuv420p[c];[a][b][c]concat=n=3"])
            .args(["-f", "lavfi", "-i", "sine=frequency=650:duration=3", "-c:v", "libx264", "-g", "25", "-c:a", "aac"])
            .arg(&src)
            .output()
            .unwrap();
        assert!(made.status.success(), "{}", String::from_utf8_lossy(&made.stderr));
        let probe = |file: &Path| {
            let out = hidden(Command::new(tool("ffprobe.exe")))
                .args(["-v", "error", "-show_entries", "stream=codec_type,width,height:format=duration", "-of", "json"])
                .arg(file)
                .output()
                .unwrap();
            serde_json::from_slice::<serde_json::Value>(&out.stdout).unwrap()
        };
        let run = |option: &str| {
            let out = tempfile::tempdir_in(dir).unwrap().keep();
            let job = Job { kind: "cut".into(), source: src.to_string_lossy().into(), option: option.into() };
            crate::engine::process(job, &out, &AtomicBool::new(false))
        };
        let mut options: Vec<_> = VIDEO
            .iter()
            // The local FFmpeg cannot always decode Theora.
            .filter(|f| **f != "ogv")
            .map(|f| (format!("{f}:normal:1.00-2.00:0"), 320, 180))
            .collect();
        options.extend(HEIGHTS.iter().skip(2).map(|h| (format!("mp4:small:1.00-2.00:{h}"), h * 16 / 9 / 2 * 2, *h)));
        options.push(("copy:normal:1.00-2.00:0".into(), 320, 180));
        for (option, w, h) in options {
            let file = run(&option).unwrap_or_else(|e| panic!("{option}: {e}"));
            let info = probe(&file);
            let video = info["streams"].as_array().unwrap().iter().find(|s| s["codec_type"] == "video").unwrap();
            assert!((video["width"].as_i64().unwrap() - w as i64).abs() <= 2, "{option} {info}");
            assert_eq!(video["height"], h, "{option}");
            let length = info["format"]["duration"].as_str().unwrap().parse::<f64>().unwrap();
            // Copied packets keep a few pictures around the cut.
            let slack = if option.starts_with("copy") { 0.3 } else { 0.13 };
            assert!((length - 1.).abs() < slack, "{option} {length}");
            if !option.starts_with("gif") {
                assert!(info["streams"].as_array().unwrap().iter().any(|s| s["codec_type"] == "audio"), "{option}");
            }
            // The whole clip is green, from the first picture on.
            let png = dir.join("first.png");
            let _ = fs::remove_file(&png);
            let shot = hidden(Command::new(tool("ffmpeg.exe")))
                .args(["-v", "error", "-i"]).arg(&file)
                .args(["-frames:v", "1"]).arg(&png).output().unwrap();
            assert!(shot.status.success(), "{option}");
            let [r, g, b] = image::open(&png).unwrap().to_rgb8()[(20, 20)].0;
            assert!(g > 200 && r < 60 && b < 60, "{option} {r} {g} {b}");
        }
        for wrong in ["mp4:normal:2-1:0", "mp4:normal:0-1", "mp4:normal:0-1:77", "mp4:normal:-1-1:0", "mp4:normal:NaN-1:0", "exe:normal:0-1:0", "mp4:best:0-1:0", "mp4:normal::0", "mp4:normal:0-1,:0"] {
            assert!(run(wrong).is_err(), "{wrong}");
        }
        // Without the green second in the middle, red is followed by blue.
        for option in ["mp4", "webm", "avi", "mpg", "gif", "copy"].map(|f| format!("{f}:normal:0.00-1.00,2.00-3.00:0")) {
            let file = run(&option).unwrap_or_else(|e| panic!("{option}: {e}"));
            let info = probe(&file);
            let length = info["format"]["duration"].as_str().unwrap().parse::<f64>().unwrap();
            assert!((length - 2.).abs() < 0.35, "{option} {length}");
            let has_sound = info["streams"].as_array().unwrap().iter().any(|s| s["codec_type"] == "audio");
            assert_eq!(has_sound, !option.starts_with("gif"), "{option}");
            for (at, blue) in [("0.4", false), ("1.6", true)] {
                let png = dir.join("joined.png");
                let _ = fs::remove_file(&png);
                let shot = hidden(Command::new(tool("ffmpeg.exe")))
                    .args(["-v", "error", "-i"]).arg(&file)
                    .args(["-ss", at, "-frames:v", "1"]).arg(&png).output().unwrap();
                assert!(shot.status.success(), "{option}");
                let [r, g, b] = image::open(&png).unwrap().to_rgb8()[(20, 20)].0;
                assert!(g < 60 && (b > 150) == blue && (r > 150) != blue, "{option} {at} {r} {g} {b}");
            }
        }
        // A subtitle over the cut and an embedded font must not break a copy.
        let srt = dir.join("line.srt");
        fs::write(&srt, "1\n00:00:00,500 --> 00:00:09,000\nlong line\n").unwrap();
        fs::write(dir.join("font.ttf"), [1u8; 500]).unwrap();
        let subtitled = dir.join("subtitled.mkv");
        let made = hidden(Command::new(tool("ffmpeg.exe")))
            .args(["-v", "error", "-i"]).arg(&src).arg("-i").arg(&srt)
            .args(["-map", "0", "-map", "1", "-c", "copy", "-c:s", "srt", "-attach"]).arg(dir.join("font.ttf"))
            .args(["-metadata:s:t", "mimetype=application/x-truetype-font"])
            .arg(&subtitled).output().unwrap();
        assert!(made.status.success(), "{}", String::from_utf8_lossy(&made.stderr));
        let out = tempfile::tempdir_in(dir).unwrap().keep();
        let job = Job { kind: "cut".into(), source: subtitled.to_string_lossy().into(), option: "copy:normal:0.00-1.00,2.00-3.00:0".into() };
        let joined = crate::engine::process(job, &out, &AtomicBool::new(false)).unwrap();
        let info = probe(&joined);
        assert!(info["streams"].as_array().unwrap().iter().any(|s| s["codec_type"] == "attachment"), "{info}");
        let pictures = probe_lines(&joined, &["-select_streams", "V:0", "-show_entries", "packet=pts_time"]);
        let mut times: Vec<f64> = pictures.iter().filter_map(|l| l.split(',').nth(1)?.parse().ok()).collect();
        times.sort_by(f64::total_cmp);
        assert!(times.len() > 40 && times.windows(2).all(|t| t[1] - t[0] < 0.2), "{times:?}");
        // A still screen is one long frame. A cut inside it keeps the picture
        // and has the chosen length.
        let still = dir.join("still.mp4");
        let made = hidden(Command::new(tool("ffmpeg.exe")))
            .args(["-v", "error", "-f", "lavfi", "-i", "color=lime:s=320x180:r=30:d=12", "-f", "lavfi", "-i", "sine=duration=12"])
            .args(["-vf", "select='lt(n,30)+gte(n,300)'", "-fps_mode", "vfr", "-c:v", "libx264", "-c:a", "aac"])
            .arg(&still).output().unwrap();
        assert!(made.status.success(), "{}", String::from_utf8_lossy(&made.stderr));
        // MKV does not say in its header that the rate changes.
        let mkv = dir.join("still.mkv");
        let copied = hidden(Command::new(tool("ffmpeg.exe")))
            .args(["-v", "error", "-i"]).arg(&still).args(["-c", "copy"]).arg(&mkv).output().unwrap();
        assert!(copied.status.success());
        for still in [&still, &mkv] {
        for (option, seconds) in [("mp4:normal:3.00-5.00:0", 2.), ("mp4:normal:0.00-0.50,3.00-5.00:0", 2.5), ("webm:normal:0.50-1.50:0", 1.), ("gif:normal:3.00-5.00:0", 2.)] {
            let out = tempfile::tempdir_in(dir).unwrap().keep();
            let job = Job { kind: "cut".into(), source: still.to_string_lossy().into(), option: option.into() };
            let file = crate::engine::process(job, &out, &AtomicBool::new(false)).unwrap_or_else(|e| panic!("{option}: {e}"));
            let length = probe(&file)["format"]["duration"].as_str().unwrap().parse::<f64>().unwrap();
            assert!((length - seconds).abs() < 0.15, "{option} {length}");
        }
        }
        // Past the end there is nothing to save.
        assert!(run("mp4:normal:8-9:0").is_err());
        assert!(run("copy:normal:8-9:0").is_err());
    }
    #[test]
    fn webp_keeps_a_percent_in_the_name() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("sale %d off.png");
        image::RgbImage::new(8, 8).save(&src).unwrap();
        let job = Job { kind: "mega".into(), source: src.to_string_lossy().into(), option: "webp:normal".into() };
        let file = crate::engine::process(job, d.path(), &AtomicBool::new(false)).unwrap();
        assert!(file.to_string_lossy().contains("sale %d off"), "{}", file.display());
    }
    #[test]
    fn mpg_takes_a_4096_wide_video() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("cinema.mp4");
        let made = hidden(Command::new(tool("ffmpeg.exe")))
            .args(["-v", "error", "-f", "lavfi", "-i", "color=s=4096x2160:r=25:d=0.2", "-c:v", "libx264", "-preset", "ultrafast"])
            .arg(&src)
            .output()
            .unwrap();
        assert!(made.status.success());
        let job = Job { kind: "mega".into(), source: src.to_string_lossy().into(), option: "mpg:normal".into() };
        crate::engine::process(job, d.path(), &AtomicBool::new(false)).unwrap();
    }
    #[test]
    fn format_matrix() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path();
        let video = dir.join("Pokus & ukázka.mp4");
        let photo = dir.join("obrázek.png");
        let subs = dir.join("titulky.srt");
        fs::write(&subs, "1\n00:00:00,000 --> 00:00:01,000\nZkouška\n\n").unwrap();
        image::RgbImage::from_pixel(123, 81, image::Rgb([27, 102, 211]))
            .save(&photo)
            .unwrap();
        let generated = hidden(Command::new(tool("ffmpeg.exe")))
            .args([
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=240x160:rate=25:duration=1",
                "-f",
                "lavfi",
                "-i",
                "sine=frequency=650:duration=1",
                "-c:v",
                "libx264",
                "-c:a",
                "aac",
            ])
            .arg(&video)
            .output()
            .unwrap();
        assert!(generated.status.success());
        let mut failed = vec![];
        let mut n = 0;
        for level in ["normal", "small", "high"] {
            for &ext in VIDEO.iter().chain(AUDIO).chain(IMAGE).chain(SUBS) {
                let src = if SUBS.contains(&ext) {
                    &subs
                } else if IMAGE.contains(&ext) {
                    &photo
                } else {
                    &video
                };
                let job = Job {
                    kind: "mega".into(),
                    source: src.to_string_lossy().into(),
                    option: format!("{ext}:{level}"),
                };
                match process(job, dir, &AtomicBool::new(false)) {
                    #[cfg(not(windows))]
                    Err(e) if e == OLD_FFMPEG && !has_avif() => n += 1,
                    Err(e) => failed.push(format!("{ext} {level} {e}")),
                    Ok(out) => {
                        assert_eq!(out.extension().unwrap(), ext);
                        if ext == "pdf" {
                            let data = fs::read(&out).unwrap();
                            assert!(data.starts_with(b"%PDF-1.4") && data.ends_with(b"%%EOF\n"));
                            if let Some(p) = std::env::var_os("VECTRA_TEST_PDF") {
                                fs::copy(out, p).unwrap();
                            }
                        } else {
                            let info = hidden(Command::new(tool("ffprobe.exe")))
                                .args([
                                    "-v",
                                    "error",
                                    "-show_entries",
                                    "stream=codec_type",
                                    "-of",
                                    "csv=p=0",
                                ])
                                .arg(&out)
                                .output()
                                .unwrap();
                            let streams = String::from_utf8_lossy(&info.stdout);
                            let expected = if AUDIO.contains(&ext) {
                                "audio"
                            } else if SUBS.contains(&ext) {
                                "subtitle"
                            } else {
                                "video"
                            };
                            if !info.status.success()
                                || !streams.contains(expected)
                                || (VIDEO.contains(&ext)
                                    && ext != "gif"
                                    && !streams.contains("audio"))
                            {
                                failed.push(format!("{ext} {level} probe {streams}"));
                            }
                            let mut dec = hidden(Command::new(tool("ffmpeg.exe")));
                            dec.args(["-v", "error", "-xerror", "-i"]).arg(out);
                            if SUBS.contains(&ext) {
                                dec.args(["-f", "srt", "-"]);
                            } else {
                                dec.args(["-f", "null", "-"]);
                            }
                            let o = dec.output().unwrap();
                            if !o.status.success() {
                                failed.push(format!(
                                    "{ext} {level} {}",
                                    String::from_utf8_lossy(&o.stderr)
                                ));
                            }
                        }
                        n += 1;
                    }
                }
            }
        }
        println!("matrix {n} files, errors {failed:?}");
        assert!(failed.is_empty());
        assert_eq!(n, 114);
        assert!(video.exists() && subs.exists() && photo.exists());
    }
}
