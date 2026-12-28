pub const INPUT: &[&str] = &[
    "mp4", "mkv", "mov", "avi", "webm", "m4v", "wmv", "mpg", "mpeg", "ts", "mts", "m2ts", "3gp",
    "flv", "ogv", "vob", "mxf", "gif", "mp3", "wav", "flac", "m4a", "aac", "opus", "ogg", "aiff",
    "aif", "wma", "ac3", "caf", "mp2", "oga", "amr", "ape", "alac", "mka", "png", "jpg", "jpeg",
    "webp", "bmp", "tiff", "tif", "ico", "avif", "tga", "ppm", "pgm", "pbm", "jfif", "jpe", "apng",
    "srt", "vtt", "ass", "ssa",
];
pub(crate) const VIDEO: &[&str] = &[
    "mp4", "mkv", "mov", "webm", "avi", "m4v", "ts", "flv", "ogv", "gif",
];
pub(crate) const AUDIO: &[&str] = &[
    "mp3", "wav", "flac", "m4a", "aac", "opus", "ogg", "aiff", "wma", "ac3", "caf",
];
pub(crate) const IMAGE: &[&str] = &[
    "png", "jpg", "webp", "bmp", "tiff", "ico", "avif", "tga", "ppm", "pdf",
];
const SUBS: &[&str] = &["srt", "vtt", "ass"];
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

pub fn convert(job: &Job, dir: &Path, stem: &str, cancel: &AtomicBool) -> Result<PathBuf> {
    let (ext, preset) = job.option.split_once(':').ok_or("Neplatná volba.")?;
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
    let dest = dir.join(format!("{stem} - QUANT.{ext}"));
    let mut c = Command::new(tool("ffmpeg.exe"));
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
        "-i",
    ])
    .arg(src);
    c.args([
        "-map_metadata",
        "-1",
        "-map_chapters",
        "-1",
        "-threads",
        "4",
    ]);
    let rate = ["96k", "192k", "256k"][q];
    if SUBS.contains(&ext) {
        let codec = match ext {
            "srt" => "srt",
            "vtt" => "webvtt",
            _ => "ass",
        };
        c.args(["-map", "0:s:0", "-c:s", codec]);
    } else if AUDIO.contains(&ext) {
        let codec = match ext {
            "mp3" => "libmp3lame",
            "wav" | "caf" => "pcm_s16le",
            "flac" => "flac",
            "m4a" | "aac" => "aac",
            "opus" => "libopus",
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
            "webp" => {
                c.args(["-c:v", "libwebp", "-quality", ["55", "82", "95"][q]]);
            }
            _ => {
                c.args(["-f", "image2", "-update", "1"]);
            }
        }
    } else if ext == "gif" {
        let (fps, width) = [(10, 480), (15, 720), (20, 960)][q];
        c.args(["-map","0:V:0","-an","-vf",&format!("fps={fps},scale='min(iw,{width})':-1:flags=lanczos,split[a][b];[a]palettegen=stats_mode=single[p];[b][p]paletteuse=new=1"),"-loop","0"]);
    } else {
        c.args([
            "-map",
            "0:V:0",
            "-map",
            "0:a:0?",
            "-vf",
            "pad=ceil(iw/2)*2:ceil(ih/2)*2",
            "-pix_fmt",
            "yuv420p",
        ]);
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
        assert_eq!(n, 102);
        assert!(video.exists() && subs.exists() && photo.exists());
    }
}
