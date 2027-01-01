//! macOS recording and FFmpeg adapters. Keep platform probes
//! and fallback implementations outside the shared conversion tables.
use super::{Result, check, run, media_input_options, tool};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::atomic::AtomicBool,
};

/// FFmpeg can amplify only the noise floor when the integrated meter has
/// no reading. Check the final loudnorm report before publishing the file.
/// The JSON report on stderr works with earlier builds without stats_file.
pub(super) fn measured_loudness(log: &Path) -> bool {
    use std::io::{Read, Seek, SeekFrom};

    #[derive(serde::Deserialize)]
    struct Levels {
        input_i: String,
        output_i: String,
    }
    fn read_report(log: &Path) -> Option<Levels> {
        let mut file = fs::File::open(log).ok()?;
        let offset = file.metadata().ok()?.len().saturating_sub(8192);
        file.seek(SeekFrom::Start(offset)).ok()?;
        let mut tail = Vec::new();
        file.take(8192).read_to_end(&mut tail).ok()?;
        let start = tail.iter().rposition(|b| *b == b'{')?;
        let end = tail[start..].iter().position(|b| *b == b'}')?;
        serde_json::from_slice(&tail[start..=start + end]).ok()
    }
    read_report(log).is_some_and(|levels| {
        [levels.input_i, levels.output_i].iter().all(|v| v.parse::<f64>().is_ok_and(f64::is_finite))
    })
}

#[test]
fn require_finite_loudness_on_both_sides() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("log");
    for (report, accepted) in [
        (r#"{"input_i":"-22.43","output_i":"-14.01"}"#, true),
        (r#"{"input_i":"-inf","output_i":"-8.85"}"#, false),
        (r#"{"input_i":"-19","output_i":"NaN"}"#, false),
        (r#"{"input_i":"-19"}"#, false),
        ("{incomplete", false),
        ("", false),
    ] {
        fs::write(&path, format!("{}\n{report}\nsize= 12KiB", "x".repeat(9000))).unwrap();
        assert_eq!(measured_loudness(&path), accepted);
    }
}

/// Five seconds of pre-gain levels. Keep the gain policy shared with the
/// desktop recorder and respect the native control's narrower upper limit.
pub fn tune_narration(request: &str) -> Result<String> {
    #[derive(serde::Deserialize)]
    struct Levels {
        peak: f32,
        blocks: Vec<f32>,
    }

    let invalid = "Invalid narration measurement.";
    let Levels { peak, blocks } = serde_json::from_str(request).map_err(|_| invalid)?;
    if blocks.len() != 500 || !peak.is_finite() || peak < 0.0
        || blocks.iter().any(|&rms| !rms.is_finite() || rms < 0.0 || rms > peak + 0.000_001)
    {
        return Err(invalid.into());
    }
    if peak >= 0.999 {
        return Ok("clipped".into());
    }
    Ok(match crate::narration_core::tune(blocks, peak) {
        Some((gain, _, _, _)) => format!("{:.1}", gain.clamp(-20.0, 24.0)),
        None => "insufficient".into(),
    })
}

#[test]
fn narration_gain_requires_consistent_levels_and_respects_the_slider() {
    fn check(peak: f32, blocks: &[f32]) -> Result<String> {
        tune_narration(&serde_json::json!({"peak": peak, "blocks": blocks}).to_string())
    }
    let mut blocks = [0.03; 500];
    blocks[..100].fill(0.0001);
    assert_eq!(check(0.2, &blocks).unwrap(), "10.5");
    assert_eq!(check(1.0, &blocks).unwrap(), "clipped");
    assert_eq!(check(0.0, &[0.0; 500]).unwrap(), "insufficient");
    assert!(check(f32::NAN, &blocks).is_err());
    assert!(check(0.01, &blocks).is_err());
    assert!(check(0.2, &blocks[..499]).is_err());
    blocks[100..].fill(0.003);
    assert_eq!(check(0.004, &blocks).unwrap(), "24.0");
    blocks.fill(0.0001);
    blocks[..10].fill(0.1);
    assert_eq!(check(0.2, &blocks).unwrap(), "insufficient");
}

/// AudioToolbox supplies the PCM range for a finalized 48 kHz mono take.
/// Work in 10 ms frames. Keep the saved input and any existing output intact.
pub fn clean_narration(request: &str, cancel: &AtomicBool) -> Result<String> {
    use crate::narration_core::{Chain, FRAME, Wav};
    use std::{
        io::{BufReader, Read, Seek, SeekFrom},
        os::unix::fs::{MetadataExt, OpenOptionsExt},
    };

    #[derive(serde::Deserialize)]
    struct Take {
        source: PathBuf,
        destination: PathBuf,
        device: u64,
        inode: u64,
        offset: u64,
        frames: u64,
    }

    let invalid = "Expected a complete mono narration WAV.";
    let take: Take = serde_json::from_str(request).map_err(|_| invalid)?;
    check(cancel)?;
    let mut input = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&take.source)
        .map_err(super::err)?;
    let info = input.metadata().map_err(super::err)?;
    if !info.is_file() || info.dev() != take.device || info.ino() != take.inode
        || take.offset < 44 || take.frames == 0 || take.frames > (u32::MAX as u64 - 36) / 2
        || info.len().saturating_sub(take.offset) < take.frames * 2
    {
        return Err(invalid.into());
    }
    input.seek(SeekFrom::Start(take.offset)).map_err(super::err)?;
    let mut input = BufReader::new(input);
    let mut output = Wav::create(take.destination).map_err(super::err)?;
    let mut chain = Chain::new();
    let mut remaining = take.frames as usize;
    let mut previous = 0;
    // The first RNNoise output precedes the take. Feed silence once at
    // the end to recover the last samples, including a partial frame.
    loop {
        check(cancel)?;
        let n = remaining.min(FRAME);
        let mut bytes = [0; FRAME * 2];
        input.read_exact(&mut bytes[..n * 2]).map_err(super::err)?;
        let mut frame = std::array::from_fn(|i| {
            i16::from_le_bytes([bytes[i * 2], bytes[i * 2 + 1]]) as f32 / 32768.
        });
        chain.denoise(&mut frame);
        output.write(&frame[..previous]).map_err(super::err)?;
        if n == 0 {
            break;
        }
        remaining -= n;
        previous = n;
    }
    check(cancel)?;
    output.finish().map_err(super::err)?;
    Ok("saved".into())
}

/// Library cuts use integer milliseconds on the wire, independent of locale.
pub(super) fn trim(src: &Path, option: &str, dir: &Path, stem: &str, cancel: &AtomicBool) -> Result<PathBuf> {
    let invalid = "Choose a range of at least half a second within one day.";
    let mut fields = option.split(':');
    let mode = fields.next().ok_or(invalid)?;
    let mut time = || fields.next().and_then(|v| v.parse::<u32>().ok()).ok_or(invalid);
    let (a, b) = (time()?, time()?);
    if fields.next().is_some() || b > 86_400_000 || b.saturating_sub(a) < 500 {
        return Err(invalid.into());
    }
    let (start, end) = (a as f64 / 1000.0, b as f64 / 1000.0);
    let ext = src.extension().and_then(|e| e.to_str()).unwrap_or_default().to_ascii_lowercase();
    let (mut cmd, target) = match mode {
        "copy" if matches!(ext.as_str(), "mp4" | "mov" | "mkv" | "webm") => {
            // A QuickTime chapter can be both a timed data track and a
            // chapter entry. Keeping either can expose the original timeline.
            let mut cmd = super::copy_interval(src, start, end);
            cmd.args(["-map", "-0:d?", "-map_chapters", "-1"]);
            // Preserve language and track names while dropping common
            // location fields from the container and individual tracks.
            for tag in ["location=", "location-eng=", "com.apple.quicktime.location.ISO6709="] {
                cmd.args(["-metadata:g", tag, "-metadata:s", tag]);
            }
            (cmd, ext.as_str())
        }
        "mp4" => {
            let mut cmd = super::media_command();
            // A cut may start inside a long-held frame. Keep that image and
            // align the audio to the same point without encoding pre-roll.
            let times = video_fields(src, dir, cancel, "V:0", "stream=start_time:format=start_time")?;
            let delay = video_delay(times.as_deref().unwrap_or_default());
            if delay >= end {
                return Err("The selected time range contains no video.".into());
            }
            // Seeking to the first picture also drops the earlier audio.
            if start > delay {
                seek_before(&mut cmd, src, start);
            }
            cmd.args(media_input_options(src)).arg("-i").arg(src);
            cmd.args(["-af", &format!("atrim=start={start:.3},asetpts=PTS-{start:.3}/TB")]);
            cmd.args(["-t", &format!("{:.3}", end - start)]).args(super::OMIT_SOURCE_TAGS);
            // A one-frame-per-second slideshow still needs subsecond cuts.
            let selected = on_grid(start, &crate::extras::source_fps(20), (delay - start).max(0.0));
            super::encode_mp4(&mut cmd, "18", &format!("{selected},pad=ceil(iw/2)*2:ceil(ih/2)*2"));
            (cmd, "mp4")
        }
        _ => return Err("Choose a supported video format.".into()),
    };
    let out = dir.join(format!("{stem} - trim.{target}"));
    cmd.args(["-abort_on", "empty_output"]).arg(&out);
    run(cmd, dir, cancel)?;
    Ok(out)
}

fn discontinuous_clock(ext: &str) -> bool {
    matches!(ext, "ts" | "mts" | "m2ts" | "mpg" | "mpeg" | "vob" | "ogv")
}

// AVI indices can round up to the following intra frame. Seek one stream
// tick early, even when a slide is held for several seconds. Without a
// usable time base it is safer to read from the start.
fn avi_tick(src: &Path) -> Option<u64> {
    let output = super::hidden(Command::new(tool("ffprobe.exe")))
        .args(["-v", "quiet", "-protocol_whitelist", "file,pipe", "-f", "avi",
               "-probesize", "8388608", "-analyzeduration", "5000000",
               "-select_streams", "V:0", "-show_entries", "stream=time_base", "-of", "csv=p=0"])
        .arg(src).output().ok()?;
    if !output.status.success() {
        return None;
    }
    let (a, b) = std::str::from_utf8(&output.stdout).ok()?.trim().split_once('/')?;
    let (a, b) = (a.parse::<u32>().ok()?, b.parse::<u32>().ok()?);
    (a > 0 && b > 0).then(|| (u64::from(a) * 1_000_000).div_ceil(u64::from(b)))
}

/// Retain the source timeline and compare in microseconds. Read unindexed
/// FLV and streams with discontinuities in order to avoid skipping a GOP.
fn seek_before(cmd: &mut Command, src: &Path, at: f64) {
    let ext = src.extension().unwrap_or_default().to_ascii_lowercase();
    let ext = ext.to_str().unwrap_or("");
    if at <= 0.0 || discontinuous_clock(ext) || ext == "flv" {
        return;
    }
    let seek = if ext == "avi" {
        if at <= 1.0 { return }
        let Some(tick) = avi_tick(src) else { return };
        let target = (at * 1_000_000.0).round() as u64;
        if tick >= target { return }
        format!("{}us", target - tick)
    } else {
        format!("{at:.6}")
    };
    cmd.args(["-copyts", "-start_at_zero", "-noaccurate_seek", "-ss", &seek]);
}

/// With discontinuous timestamps FFmpeg re-bases a video-only export on
/// the first selected track. Retain the audio origin, even for a still,
/// by selecting the tracks on a zero-packet null output. No audio decode.
pub(super) fn frame_origin(cmd: &mut Command, src: &Path) {
    let ext = src.extension().unwrap_or_default().to_ascii_lowercase();
    if discontinuous_clock(ext.to_str().unwrap_or("")) {
        cmd.args(["-map", "0:V:0", "-map", "0:a:0?", "-c", "copy", "-frames", "0", "-f", "null", "-"]);
    }
}

fn video_delay(times: &str) -> f64 {
    let mut fields = times.lines().filter(|s| !s.is_empty());
    let mut next = || fields.next()?.split(',').next()?.parse::<f64>().ok();
    match (next(), next()) {
        (Some(video), Some(origin)) if video.is_finite() && origin.is_finite() => (video - origin).max(0.0),
        _ => 0.0,
    }
}

/// Sample a held frame in the same way for both preview and export.
fn on_grid(offset: f64, fps: &str, delay: f64) -> String {
    // Rounding up keeps the last frame at or before each grid point.
    let micros = (offset * 1_000_000.0).round() as u64;
    format!("settb=AVTB,setpts=PTS-{micros},{fps}:start_time={delay:.6}:round=up:eof_action=pass")
}

pub(super) fn frame_filter(cmd: &mut Command, src: &Path, at: f64) -> String {
    // Both callers take just the first output frame.
    // A millisecond output grid queued hundreds of redundant 4K frames.
    seek_before(cmd, src, at);
    on_grid(at, "fps=1", 0.0)
}

/// Image viewers often ignore sample aspect ratio (SAR). Bake it into
/// the raster, limiting width expansion to 2x even with unusual metadata.
pub(crate) fn square_pixels(gif_width: Option<u32>) -> String {
    let (cap, flags) = match gif_width {
        Some(w) => (format!("min(2*iw,{w})"), ":flags=lanczos"),
        None => ("2*iw".into(), ""),
    };
    format!("scale=w='clip(round(iw*sar),1,{cap})':h='clip(round(ow/dar),1,ih)'{flags},setsar=1")
}

pub fn thumbnail_command(kind: &str, src: &Path, option: &str, png: bool) -> Result<Command> {
    if !src.is_absolute() || !src.is_file() {
        return Err("Vyber existující místní soubor.".into());
    }
    let mut cmd = super::media_command();
    let filter = match kind {
        "frame" => frame_filter(&mut cmd, src, super::frame_time(option)?),
        "turn" | "vcrop" => crate::extras::geometry(kind, option)?,
        "reframe" if option != "auto" => crate::extras::geometry("vcrop", "tall")?,
        _ => "null".into(),
    };
    cmd.args(media_input_options(src)).arg("-i").arg(src);
    if kind == "frame" {
        frame_origin(&mut cmd, src);
    }
    cmd.args([
        "-map", "0:V:0", "-frames:v", "1", "-an", "-vf",
        &format!("{filter},scale=w='clip(round(216*dar),1,384)':h='clip(round(384/dar),1,216)',setsar=1"),
    ]);
    if png {
        // PNG carries the HDR transfer function and primaries through to
        // Core Image. Keep exactly the same sampling and crop as SDR.
        cmd.args(["-c:v", "png", "-threads:v", "1", "-compression_level", "1"]);
    } else {
        cmd.args(["-q:v", "3", "-c:v", "mjpeg"]);
    }
    cmd.args(["-f", "image2pipe", "pipe:1"]);
    Ok(cmd)
}

/// Reopen the whole clip. Seeking back to its first video keyframe with
/// -stream_loop can omit audio that starts before the first picture.
pub(super) fn repeat_input(cmd: &mut Command, src: &Path, count: u32, dir: &Path) -> Result<()> {
    // Only a fixed, relative name reaches the concat parser, even when
    // the source path contains quotes, percent patterns or newlines.
    std::os::unix::fs::symlink(src, dir.join("clip")).map_err(super::err)?;
    let list = dir.join("repeat.ffconcat");
    fs::write(&list, "file clip\n".repeat(count as usize)).map_err(super::err)?;
    cmd.args(["-f", "concat", "-safe", "1", "-i"]).arg(list);
    Ok(())
}

pub(crate) fn preserve_vfr(cmd: &mut Command, src: &Path, dir: &Path, cancel: &AtomicBool) -> Result<()> {
    // With reordered H.264 frames FFmpeg can shorten a long final sample
    // to the nominal frame interval. Keep B-frames on constant-rate video.
    if variable_rate(src, dir, cancel)? {
        cmd.args(["-bf", "0"]);
    }
    Ok(())
}

pub(crate) fn variable_rate(src: &Path, dir: &Path, cancel: &AtomicBool) -> Result<bool> {
    let rates = video_fields(src, dir, cancel, "V:0", "stream=r_frame_rate,avg_frame_rate")?;
    Ok(rates
        .as_deref()
        .and_then(|s| s.trim().split_once(','))
        .is_some_and(|(a, b)| a != b && a != "0/0" && b != "0/0"))
}

fn video_fields(
    src: &Path,
    dir: &Path,
    cancel: &AtomicBool,
    stream: &str,
    fields: &str,
) -> Result<Option<String>> {
    let info = dir.join("video-info.csv");
    let mut probe = Command::new(tool("ffprobe.exe"));
    probe
        .args([
            "-v",
            "error",
            "-protocol_whitelist",
            "file,pipe",
            "-select_streams",
            stream,
            "-show_entries",
            fields,
            "-of",
            "csv=p=0",
            "-o",
        ])
        .arg(&info)
        .args(media_input_options(src))
        .arg(src);
    let probed = run(probe, dir, cancel).is_ok();
    // Older standalone FFprobes may lack -o. Let FFmpeg handle the source
    // normally in that case, but never start it after cancellation.
    check(cancel)?;
    Ok(if probed {
        fs::read_to_string(info).ok()
    } else {
        None
    })
}

// Homebrew distributes FFmpeg with several different codec selections.
// Prefer the existing QUANT encoders when they are present.
pub(crate) fn has_encoder(name: &str) -> bool {
    static ENCODERS: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    ENCODERS
        .get_or_init(|| {
            super::hidden(Command::new(tool("ffmpeg.exe")))
                .args(["-hide_banner", "-encoders"])
                .output()
                .map(|v| String::from_utf8_lossy(&v.stdout).into_owned())
                .unwrap_or_default()
        })
        .lines()
        .any(|line| line.split_whitespace().nth(1) == Some(name))
}

/// An AVIF can store color and opacity separately and pad the visible area.
/// Mapping the first AV1 stream alone loses alpha and can crop odd edges.
pub(crate) fn decode_avif(src: &Path, dir: &Path, cancel: &AtomicBool) -> Result<PathBuf> {
    let frame = dir.join("avif-input.png");
    let mut decode = Command::new("/usr/bin/sips");
    decode.args(["-s", "format", "png"]).arg(src).arg("--out").arg(&frame);
    run(decode, dir, cancel)?;
    check(cancel)?;
    Ok(frame)
}

/// A single AV1 stream drops alpha. Reserve it for known opaque inputs
/// large enough for an SVT-AV1 packet. FFmpeg handles other formats through
/// the same lossless RGBA frame as the WebP fallback.
pub(crate) fn needs_imageio(src: &Path) -> bool {
    use image::{ImageDecoder, ImageFormat};
    let decoder = image::ImageReader::open(src)
        .and_then(|input| input.with_guessed_format())
        .ok()
        // Only trust opacity for formats where both readers agree on alpha.
        // FFmpeg can use a fourth BMP byte that other decoders treat as padding.
        .filter(|input| {
            matches!(input.format(), Some(ImageFormat::Png | ImageFormat::Jpeg | ImageFormat::WebP))
        })
        .and_then(|input| input.into_decoder().ok());
    let Some(decoder) = decoder else { return true };
    let (w, h) = decoder.dimensions();
    decoder.color_type().has_alpha()
        || w.saturating_mul(h) < 16
        || (!has_encoder("libaom-av1") && !has_encoder("libsvtav1"))
}

pub(crate) fn imageio_avif(
    command: Command,
    dir: &Path,
    dest: &Path,
    quality: usize,
    cancel: &AtomicBool,
) -> Result<()> {
    let frame = rgba_frame(command, dir, cancel)?;
    let mut encode = Command::new("/usr/bin/sips");
    encode
        .args([
            "-s",
            "format",
            "avif",
            "-s",
            "formatOptions",
            ["55", "82", "95"][quality],
        ])
        .arg(&frame)
        .arg("--out")
        .arg(dest);
    run(encode, dir, cancel)
}

/// FFmpeg can decode more inputs than image. Transfer its
/// first frame through a lossless RGBA PNG to retain alpha.
pub(crate) fn lossless_webp(command: Command, dir: &Path, dest: &Path, cancel: &AtomicBool) -> Result<()> {
    let frame = rgba_frame(command, dir, cancel)?;
    let pixels = crate::pictures::read(&frame, |size, _, _| size * 3.)?;
    check(cancel)?;
    crate::pictures::save(pixels, dest, "webp")
}

fn rgba_frame(mut command: Command, dir: &Path, cancel: &AtomicBool) -> Result<PathBuf> {
    let frame = dir.join("frame.png");
    command
        .args(["-c:v", "png", "-pix_fmt", "rgba", "-update", "1"])
        .arg(&frame);
    run(command, dir, cancel)?;
    check(cancel)?;
    Ok(frame)
}
