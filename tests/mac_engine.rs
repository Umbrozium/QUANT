//! CLI tests use synthetic local files and temporary app layouts only.
//! The media tests require FFmpeg and FFprobe. Run the cli_ tests on
//! a minimal macOS runner without any third-party tools.
#![cfg(target_os = "macos")]

use quant::engine::tool;
use std::{
    collections::HashSet,
    fs,
    os::unix::{ffi::OsStrExt, fs::{PermissionsExt, symlink}},
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    thread,
    time::{Duration, Instant},
};

const ENGINE: &str = env!("CARGO_BIN_EXE_quant-mac-engine");

// Traverse the actual filter builder. A new menu choice without a matching
// implementation must fail in CI, before anyone can select it on a Mac.
#[test]
fn cli_catalog_presets_build_filters() {
    use quant::{engine::Job, extras};
    let catalog: Vec<serde_json::Value> = serde_json::from_str(include_str!("../ui/en.json")).unwrap();
    // The Mac routes file/media rows directly. Catch new or reclassified
    // jobs here, even on a minimal runner without FFmpeg or ONNX models.
    let exports: HashSet<_> = catalog.iter()
        .filter(|row| row["type"] == "file" && row["category"] == "media" && row["disabled"] != true)
        .map(|row| row["id"].as_str().unwrap())
        .collect();
    let special = ["mega", "gif", "frame", "mute", "volume", "compress", "extract", "fit", "reframe", "voicesplit"];
    let supported: HashSet<_> = extras::VIDEO.iter().chain(extras::AUDIO).copied().chain(special)
        .filter(|kind| !catalog.iter().any(|row| row["id"] == *kind && row["disabled"] == true))
        .collect();
    assert_eq!(exports, supported, "file/media catalog and engine disagree");
    for &kind in extras::VIDEO.iter().chain(extras::AUDIO) {
        let row = catalog.iter().find(|row| row["id"] == kind).expect(kind);
        if row["disabled"] == true { continue }
        let check = |option: &str| {
            let job = Job { kind: kind.into(), source: String::new(), option: option.into() };
            if kind == "repeat" { extras::repeat_count(option)?; }
            extras::filters(&job, &mut Command::new("ffmpeg"))
        };
        if let Some(options) = row["options"].as_object() {
            // A valid list can still point at an unsupported default.
            let default = row["opt"].as_str().expect(kind);
            assert!(options.contains_key(default), "{kind} has an unknown default {default}");
            for option in options.keys() {
                check(option).unwrap_or_else(|e| panic!("{kind}/{option}: {e}"));
            }
            assert!(check("unknown").is_err(), "{kind}");
        } else {
            check(row["opt"].as_str().unwrap_or_default()).expect(kind);
        }
    }
}

fn input_request(args: &[&str], input: &[u8]) -> Output {
    use std::io::Write;
    let mut process = Command::new(ENGINE)
        .args(args)
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped())
        .env_clear().env("PATH", "/nonexistent")
        .spawn().unwrap();
    process.stdin.take().unwrap().write_all(input).unwrap();
    process.wait_with_output().unwrap()
}

#[test]
fn cli_narration_checks_identity_preserves_length_and_refuses_overwrites() {
    use quant::narration_core::{FRAME, Wav};
    use std::os::unix::fs::MetadataExt;
    let folder = tempfile::tempdir().unwrap();
    for frames in [1, FRAME - 1, FRAME, FRAME + 1, FRAME * 5 + 13] {
        let source = folder.path().join(format!("Grüße {frames}.wav"));
        let target = folder.path().join(format!("Clean {frames}.wav"));
        let mut take = Wav::create(source.clone()).unwrap();
        take.write(&vec![0.25; frames]).unwrap();
        take.finish().unwrap();
        let original = fs::read(&source).unwrap();
        let file = source.metadata().unwrap();
        let request = |size, inode| input_request(&["--clean-narration"], &serde_json::to_vec(
            &serde_json::json!({"source": source, "destination": target, "device": file.dev(),
                                "inode": inode, "offset": 44, "frames": size})
        ).unwrap());
        failed(request(0, file.ino()));
        failed(request(frames + 1, file.ino()));
        failed(request(frames, file.ino() ^ 1));
        assert!(!target.exists());
        checked(request(frames, file.ino()));
        let clean = fs::read(&target).unwrap();
        assert_eq!(clean.len(), original.len());
        assert_eq!(&clean[..44], &original[..44]);
        assert_ne!(clean, original);
        failed(request(frames, file.ino()));
        assert_eq!(fs::read(&target).unwrap(), clean);
        assert_eq!(fs::read(&source).unwrap(), original);
    }
}

#[test]
fn cli_qr_encodes_the_exact_stdin_bytes() {
    let modules = |input: &[u8]| checked(input_request(&["--qr-modules"], input));
    let input = "  Ořešák 🌎\n\0  ";
    let code = quant::engine::qr_symbol(input).unwrap();
    let result = modules(input.as_bytes());
    let (side, grid) = std::str::from_utf8(&result).unwrap().trim_end().split_once('\n').unwrap();
    assert_eq!(side, code.width().to_string());
    assert_eq!(grid.len(), code.width() * code.width());
    for (i, bit) in grid.bytes().enumerate() {
        let dark = code[(i % code.width(), i / code.width())] == qrcode::Color::Dark;
        assert_eq!(bit, if dark { b'1' } else { b'0' });
    }
    assert!(modules(&[b'9'; 5596]).starts_with(b"177\n"));
    for input in [&b" "[..], &[0xff], &[b'a'; 2332], &[b'0'; 5597]] {
        assert_eq!(modules(input), b"null\n");
    }
}

#[test]
fn cli_download_plan_is_offline_and_canonical() {
    fn plan(kind: &str, choice: &str, input: &str) -> Output {
        input_request(&["--download-plan", kind, choice], input.as_bytes())
    }
    let input = "youtu.be/abcdefghijk?utm=discarded";
    let raw = checked(plan("ytvideo", "720", input));
    let prepared: serde_json::Value = serde_json::from_slice(&raw).unwrap();
    assert_eq!(prepared["url"], "https://www.youtube.com/watch?v=abcdefghijk");
    assert_eq!(prepared["combined"], serde_json::json!(["-t", "mp4", "-f", "b[height<=720]/b"]));
    let checked_options = prepared["checked"].as_array().unwrap();
    let position = |flag: &str| checked_options.iter().position(|arg| arg == flag).unwrap();
    assert!(checked_options.iter().any(|arg| arg == "--check-formats"));
    assert!(position("-t") < position("-S"), "The MP4 preset overrides earlier format preferences");
    assert!(!prepared.to_string().contains("discarded"));
    assert_eq!(checked(plan("twittervideo", "720", input)), b"null\n");
    assert_eq!(checked(plan("ytvideo", "720", &"x".repeat(8193))), b"null\n");
    // 480p became valid in 1.25. Keep the invalid case independent of new presets.
    let low: serde_json::Value = serde_json::from_slice(&checked(plan("ytvideo", "480", input))).unwrap();
    assert_eq!(low["combined"][3], "b[height<=480]/b");
    failed(plan("ytvideo", "not-a-resolution", input));
    failed(plan("instagramvideo", "720", "instagram.com/p/ABC123/"));
    failed(plan("tiktokvideo", "--invalid", "vm.tiktok.com/ZY123456/"));
}

fn checked(output: Output) -> Vec<u8> {
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    output.stdout
}

fn job(kind: &str, src: &Path, option: &str, folder: &Path) -> Command {
    let mut cmd = Command::new(ENGINE);
    cmd.args(["--json", kind]).arg(src).arg(option).arg(folder);
    cmd
}

fn result(output: Output) -> PathBuf {
    let [path]: [PathBuf; 1] = serde_json::from_slice(&checked(output)).unwrap();
    assert!(path.is_absolute() && path.is_file(), "{path:?}");
    path
}

fn failed(output: Output) -> String {
    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    let message = String::from_utf8(output.stderr).unwrap();
    assert!(!message.trim().is_empty() && !message.contains("panicked"), "{message}");
    message
}

#[test]
fn cli_concurrent_lossless_exports_preserve_names_pixels_and_existing_files() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let folder = root.join("Ü & # [folder]");
    let images = folder.join("Images");
    fs::create_dir_all(&images).unwrap();
    let name = "α '$(touch injected)' 100%\nend";
    let source = root.join(format!("{name}.png"));
    let pixels = image::RgbaImage::from_fn(29, 13, |x, y| {
        image::Rgba([x as u8 * 8, y as u8 * 20, 193, (x + 4 * y) as u8 + 1])
    });
    pixels.save(&source).unwrap();
    let old = images.join(format!("{name} - convert.webp"));
    let dangling = images.join(format!("{name} - convert (2).webp"));
    let target = root.join("missing");
    fs::write(&old, b"existing output").unwrap();
    symlink(&target, &dangling).unwrap();
    let children: Vec<_> = (0..8).map(|_| {
        job("convert", Path::new(source.file_name().unwrap()), "webp", Path::new(folder.file_name().unwrap()))
            .current_dir(&root)
            .stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap()
    }).collect();
    let mut distinct = HashSet::new();
    for child in children {
        let output = result(child.wait_with_output().unwrap());
        assert_eq!(output.parent(), Some(images.as_path()));
        assert_eq!(image::open(&output).unwrap().to_rgba8(), pixels);
        assert!(distinct.insert(output));
    }
    assert_eq!(fs::read(old).unwrap(), b"existing output");
    assert_eq!(fs::read_link(dangling).unwrap(), target);
    assert!(!target.exists() && !root.join("injected").exists());
    assert_eq!(image::open(source).unwrap().to_rgba8(), pixels);
    assert_eq!(fs::read_dir(folder).unwrap().count(), 1);
    assert_eq!(fs::read_dir(images).unwrap().count(), 10);
}

#[test]
fn cli_rejects_redirected_categories_but_accepts_a_selected_root_alias() {
    let temp = tempfile::tempdir().unwrap();
    let folder = temp.path().join("Exports");
    let other = temp.path().join("Elsewhere");
    let root = temp.path().join("Selected");
    fs::create_dir(&folder).unwrap();
    fs::create_dir(&other).unwrap();
    symlink(&folder, &root).unwrap();
    let images = folder.join("Images");
    symlink(&other, &images).unwrap();
    failed(job("qr", Path::new("local sample"), "", &root).output().unwrap());
    assert_eq!(fs::read_dir(&other).unwrap().count(), 0);
    assert_eq!(fs::read_link(&images).unwrap(), other);
    fs::remove_file(&images).unwrap();
    let exported = result(job("qr", Path::new("local sample"), "", &root).output().unwrap());
    assert_eq!(exported.parent().unwrap().canonicalize().unwrap(), images.canonicalize().unwrap());
}

#[test]
fn cli_routes_both_mac_entry_points_and_rejects_bad_requests_without_output() {
    let temp = tempfile::tempdir().unwrap();
    let folder = temp.path().join("exports");
    let source = temp.path().join("bad.png");
    fs::write(&source, b"not a PNG").unwrap();
    for binary in [ENGINE, env!("CARGO_BIN_EXE_QUANT")] {
        let version = checked(Command::new(binary).arg("--version").output().unwrap());
        assert_eq!(version, concat!("quant-mac-engine ", env!("CARGO_PKG_VERSION"), "\n").as_bytes());
    }
    failed(Command::new(ENGINE).arg(std::ffi::OsStr::from_bytes(b"\xff")).output().unwrap());
    failed(job("convert", &source, "webp", &folder).output().unwrap());
    failed(job("qr", Path::new("   "), "", &folder).output().unwrap());
    failed(job("voicesplit", &source, "4", &folder).output().unwrap());
    failed(job("frame", &source, "NaN", &folder).output().unwrap());
    failed(job("qr", Path::new("ok"), "", &source).output().unwrap());
    assert_eq!(fs::read(source).unwrap(), b"not a PNG");
    assert_eq!(fs::read_dir(folder).unwrap().count(), 0);
}

#[test]
fn cli_thumbnail_uses_the_export_geometry_and_validates_the_frame() {
    use quant::engine::thumbnail_command;
    let input = tempfile::NamedTempFile::with_suffix(".ts").unwrap();
    let src = input.path();
    for (kind, option) in [("turn", "sideways"), ("frame", "nan"), ("frame", "-1"), ("frame", "86401")] {
        assert!(thumbnail_command(kind, src, option, false).is_err());
    }
    let args = |kind, option| thumbnail_command(kind, src, option, false).unwrap()
        .get_args().map(|arg| arg.to_string_lossy().into_owned()).collect::<Vec<_>>();
    let frame = args("frame", "6.25");
    assert!(!frame.iter().any(|a| a == "-ss"));
    assert!(frame.iter().any(|a| a.starts_with("settb=AVTB,setpts=PTS-6250000,")));
    let indexed = tempfile::NamedTempFile::with_suffix(".mp4").unwrap();
    let fast = thumbnail_command("frame", indexed.path(), "6.25", false).unwrap();
    let png = thumbnail_command("frame", indexed.path(), "6.25", true).unwrap();
    assert!(png.get_args().any(|a| a == "png"));
    let filter = |command: &Command| command.get_args().skip_while(|a| *a != "-vf").nth(1).unwrap().to_owned();
    assert_eq!(filter(&fast), filter(&png));
    assert!(fast.get_args().any(|a| a == "6.250000"));
    assert!(args("turn", "right").iter().any(|a| a.starts_with("transpose=clock,")));
    assert_eq!(args("vcrop", "tall"), args("reframe", "center"));
    assert_eq!(frame.last().unwrap(), "pipe:1");
}

fn eventually(mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(4);
    while !ready() {
        assert!(Instant::now() < deadline, "Timed out waiting for the engine or its process group");
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn cli_cancellation_reaps_the_bundled_tool_and_its_child() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let tools = root.join("App with spaces.app/Contents/Resources/tools");
    fs::create_dir_all(&tools).unwrap();
    let engine = tools.join("quant-mac-engine");
    fs::copy(ENGINE, &engine).unwrap();
    let wrapper = tools.join("ffmpeg");
    // A slow encoder stand-in lets us interrupt a known in-progress write
    // and check the whole process group even on CI without FFmpeg.
    fs::write(&wrapper, r#"#!/bin/sh
for arg in "$@"; do output="$arg"; done
printf partial > "$output"
/bin/sleep 8 &
child=$!
echo "$$ $child" > "$TEST_PIDS"
wait "$child"
"#).unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o755)).unwrap();
    let source = root.join("recording.wav");
    fs::write(&source, b"source").unwrap();
    let folder = root.join("exports");
    for signal in [libc::SIGTERM, libc::SIGINT] {
        let pids = root.join(format!("pids-{signal}"));
        let mut engine = Command::new(&engine).arg("volume").arg(&source).arg("150").arg(&folder)
            .env("TEST_PIDS", &pids).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
        eventually(|| fs::read_to_string(&pids).is_ok_and(|s| s.ends_with('\n')));
        let workers: Vec<libc::pid_t> = fs::read_to_string(&pids).unwrap()
            .split_whitespace().map(|p| p.parse().unwrap()).collect();
        assert_eq!(workers.len(), 2);
        let staging_modes: Vec<_> = fs::read_dir(&folder).unwrap().flatten()
            .filter(|entry| entry.file_name().as_bytes().starts_with(b".quant-"))
            .map(|entry| entry.metadata().unwrap().permissions().mode() & 0o777)
            .collect();
        // SAFETY: this is our own live and unreaped engine child.
        assert_eq!(unsafe { libc::kill(engine.id() as _, signal) }, 0);
        eventually(|| engine.try_wait().unwrap().is_some());
        assert!(failed(engine.wait_with_output().unwrap()).contains("Cancelled"));
        for pid in workers {
            // SAFETY: signal zero only checks whether this worker exists.
            eventually(|| unsafe { libc::kill(pid, 0) } == -1
                && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH));
        }
        assert_eq!(fs::read_dir(&folder).unwrap().count(), 0);
        assert_eq!(staging_modes, [0o700]);
        assert_eq!(fs::read(&source).unwrap(), b"source");
    }
}

fn ffmpeg() -> Command {
    let mut cmd = Command::new(tool("ffmpeg.exe"));
    cmd.args(["-v", "error", "-nostdin"]);
    cmd
}

fn generate(dir: &Path, filter: &str, args: &[&str]) {
    checked(ffmpeg().current_dir(dir).args(["-f", "lavfi", "-i", filter]).args(args).output().unwrap());
}

#[test]
fn media_mega_skips_bitmap_subtitles_before_the_first_text_track() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    // A PGS clear event (128 x 96 composition, zero objects, end segment).
    // This puts a real graphic stream ahead of two different languages.
    fs::write(root.join("graphic.sup"), [
        0x50, 0x47, 0, 1, 9, 0x6e, 0, 1, 9, 0x6e, 0x16, 0, 11,
        0, 128, 0, 96, 0x30, 0, 1, 0, 0, 0, 0,
        0x50, 0x47, 0, 1, 9, 0x6e, 0, 1, 9, 0x6e, 0x80, 0, 0,
    ]).unwrap();
    for (name, text) in [("first.srt", "東京"), ("second.srt", "Grüße")] {
        fs::write(root.join(name), format!("1\n00:00:00,120 --> 00:00:00,880\n{text}\n")).unwrap();
    }
    checked(Command::new(tool("ffmpeg.exe")).current_dir(root).args([
        "-nostdin", "-v", "error", "-f", "sup", "-i", "graphic.sup", "-i", "first.srt", "-i", "second.srt",
        "-map", "0:s", "-map", "1:s", "-map", "2:s", "-c", "copy", "-disposition:s:0", "0",
        "-disposition:s:1", "0", "-disposition:s:2", "default", "languages.mkv",
        "-map", "0:s", "-c", "copy", "graphic.mkv",
    ]).output().unwrap());
    for ext in ["srt", "ass", "vtt"] {
        let out = result(job("mega", &root.join("languages.mkv"), &format!("{ext}:normal"), root).output().unwrap());
        let cues = fs::read_to_string(out).unwrap();
        assert!(cues.contains("東京") && !cues.contains("Grüße"), "{ext}: {cues}");
    }
    let output = root.join("refused");
    let message = failed(job("mega", &root.join("graphic.mkv"), "srt:normal", &output).output().unwrap());
    assert!(message.contains("needed track"), "{message}");
    assert!(!output.exists() || fs::read_dir(output).unwrap().next().is_none());
}

#[test]
fn media_mega_treats_percent_patterns_as_literal_image_paths() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let selected = image::RgbImage::from_pixel(34, 28, image::Rgb([255, 0, 0]));
    let adjacent = image::RgbImage::from_pixel(66, 32, image::Rgb([0, 0, 255]));
    for (name, neighbor) in [
        ("item%03d.png", "item001.png"),
        ("set%d/photo.PNG", "set1/photo.PNG"),
        ("100%.png", "100.png"),
        ("loop%03d.gif", "loop001.gif"), // GIF has its own demuxer.
    ] {
        let source = root.join(name);
        let other = root.join(neighbor);
        fs::create_dir_all(source.parent().unwrap()).unwrap();
        fs::create_dir_all(other.parent().unwrap()).unwrap();
        selected.save(&source).unwrap();
        adjacent.save(&other).unwrap();
        let path = result(job("mega", &source, "png:normal", root).output().unwrap());
        let stem = source.file_stem().unwrap().to_str().unwrap();
        assert_eq!(path.file_name().unwrap().to_str().unwrap(), format!("{stem} - QUANT.png"));
        let actual = image::open(path).unwrap().to_rgb8();
        assert_eq!(actual.dimensions(), selected.dimensions(), "{name}");
        assert!(actual == selected, "Unexpected pixels for {name}");
    }
}

#[test]
fn media_avif_keeps_the_visible_frame_and_opacity_in_both_directions() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let source = root.join("alpha.png");
    image::RgbaImage::from_fn(97, 65, |x, _| {
        let alpha = if x < 32 {
            255
        } else if x < 64 {
            128
        } else {
            0
        };
        image::Rgba([35, 173, 67, alpha])
    })
    .save(&source)
    .unwrap();
    let avif = result(job("mega", &source, "avif:normal", root).output().unwrap());
    // Check the file as seen by a native viewer as well as a second Mega job.
    let native = root.join("native.png");
    checked(
        Command::new("/usr/bin/sips")
            .args(["-s", "format", "png"])
            .arg(&avif)
            .arg("--out")
            .arg(&native)
            .output()
            .unwrap(),
    );
    let round_trip = result(job("mega", &avif, "png:normal", root).output().unwrap());
    for path in [native, round_trip] {
        let decoded = image::open(&path).unwrap().to_rgba8();
        assert_eq!(decoded.dimensions(), (97, 65), "{path:?}");
        for (x, alpha) in [(16, 255), (48, 128), (80, 0)] {
            assert!(decoded[(x, 32)][3].abs_diff(alpha) <= 3, "Lost alpha {alpha} in {path:?}");
        }
    }
    // FFmpeg carries a fourth byte in BGRA bitmaps that RGB-only readers can ignore.
    let bmp = result(job("mega", &source, "bmp:normal", root).output().unwrap());
    let from_bmp = result(job("mega", &bmp, "avif:normal", root).output().unwrap());
    let native = root.join("bmp-round-trip.png");
    checked(
        Command::new("/usr/bin/sips")
            .args(["-s", "format", "png"])
            .arg(&from_bmp)
            .arg("--out")
            .arg(&native)
            .output()
            .unwrap(),
    );
    assert!(image::open(&native).unwrap().to_rgba8()[(48, 32)][3].abs_diff(128) <= 3);
}

#[test]
fn media_avif_keeps_odd_edges_on_opaque_images() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let source = root.join("opaque.png");
    image::RgbImage::from_pixel(97, 65, image::Rgb([14, 153, 183])).save(&source).unwrap();
    let native = root.join("padded.avif");
    checked(
        Command::new("/usr/bin/sips")
            .args(["-s", "format", "avif"])
            .arg(&source)
            .arg("--out")
            .arg(&native)
            .output()
            .unwrap(),
    );
    let exported = result(job("mega", &source, "avif:normal", root).output().unwrap());
    for path in [native, exported] {
        let png = result(job("mega", &path, "png:normal", root).output().unwrap());
        assert_eq!(image::image_dimensions(&png).unwrap(), (97, 65), "{path:?}");
    }
}

#[test]
fn media_tiny_avif_from_an_ffmpeg_only_format_keeps_its_visible_size() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    // The input requires FFmpeg. Never expand its name into a numbered sequence.
    let source = root.join("single pixel%03d.ppm");
    fs::write(&source, b"P6\n1 1\n255\n\x00\x18\xfa").unwrap();
    fs::write(root.join("single pixel001.ppm"), [b"P6\n8 8\n255\n".as_slice(), &[0; 8 * 8 * 3]].concat()).unwrap();
    let avif = result(job("mega", &source, "avif:normal", root).output().unwrap());
    // ImageIO understands the clean aperture of a padded AVIF frame.
    let png = root.join("decoded.png");
    checked(Command::new("/usr/bin/sips").args(["-s", "format", "png"])
        .arg(avif).arg("--out").arg(&png).output().unwrap());
    let decoded = image::open(png).unwrap().to_rgb8();
    assert_eq!(decoded.dimensions(), (1, 1));
    assert!(decoded[(0, 0)][2] > 200);
}

#[test]
fn media_damaged_input_and_removed_silence_never_publish_header_only_files() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let folder = root.join("exports");
    let source = root.join("silent.wav");
    generate(root, "anullsrc=r=48000:cl=mono:d=2", &["silent.wav"]);
    let error = failed(job("silence", &source, "50", &folder).output().unwrap());
    assert!(error.contains("No audio remains"), "{error}");
    let error = failed(job("normalize", &source, "14", &folder).output().unwrap());
    assert!(error.contains("Could not measure loudness"), "{error}");
    fs::write(&source, b"RIFF").unwrap();
    failed(job("extract", &source, "mp3", &folder).output().unwrap());
    assert_eq!(fs::read_dir(folder).unwrap().count(), 0);
}

fn decode_audio(path: &Path) -> Vec<f64> {
    let bytes = checked(ffmpeg().arg("-i").arg(path)
        .args(["-ac", "1", "-ar", "48000", "-f", "f32le", "pipe:1"]).output().unwrap());
    bytes.chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap()) as f64).collect()
}

#[test]
fn cli_trim_rejects_bad_intervals_before_launching_ffmpeg() {
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("source.mp4");
    let folder = temp.path().join("output");
    fs::write(&input, b"fixture").unwrap();
    for opt in ["mp4:0:499", "mp4:4:2", "mp4:-1:1000", "copy:0:86400001", "copy:5:1500:1", "other:10:600"] {
        let out = failed(job("trim", &input, opt, &folder).output().unwrap());
        assert!(out.contains("half a second") || out.contains("supported video"), "{opt}: {out}");
    }
    assert_eq!(fs::read_dir(folder).unwrap().count(), 0);
}

#[test]
fn media_trim_preserves_a_held_frame_and_audio_before_the_first_picture() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let folder = root.join("output");
    generate(root, "color=black:s=80x48:r=1:d=4", &[
        "-vf", "drawbox=color=white:t=fill:enable='eq(n,2)'", "-c:v", "libx264", "slide.mkv",
    ]);
    let movie = result(job("trim", &root.join("slide.mkv"), "mp4:1250:2750", &folder).output().unwrap());
    let images = checked(ffmpeg().arg("-i").arg(movie)
        .args(["-vf", "fps=20,scale=1:1", "-f", "rawvideo", "-pix_fmt", "gray", "-"])
        .output().unwrap());
    assert_eq!(images.len(), 30);
    assert!(images[0] < 16 && images[13] < 16 && images[16] > 235 && images[29] > 235);

    generate(root, "color=red:s=80x48:r=20:d=2", &[
        "-f", "lavfi", "-i", "sine=f=500:r=48000:d=0.45,apad=whole_dur=2",
        "-vf", "setpts=PTS+0.5/TB", "-c:v", "libx264", "-c:a", "pcm_s16le", "delayed.mkv",
    ]);
    let cut = result(job("trim", &root.join("delayed.mkv"), "mp4:250:1250", &folder).output().unwrap());
    let audio = decode_audio(&cut);
    assert!((48_000..=49_024).contains(&audio.len()));
    assert!(audio[..8_000].iter().any(|x| x.abs() > 0.1));
    assert!(audio[12_000..].iter().all(|x| x.abs() < 0.01));
}

#[test]
fn media_filters_keep_the_start_and_tail_in_sync() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    // A frequency sweep exposes even short delays that a periodic test tone can hide.
    generate(root, "aevalsrc=0.25*sin(2*PI*(500*t+1400*t*t)):s=48000:d=1", &["sweep.wav"]);
    check_audio(&root.join("sweep.wav"), &[("volume", "100"), ("bass", "9"), ("denoise", "20")]);
    generate(root, "aevalsrc=0.25*sin(2*PI*(500*t+1400*t*t)):s=8000:d=1", &["voice.wav"]);
    check_audio(&root.join("voice.wav"), &[("volume", "100"), ("extract", "mp3")]);
}

fn check_audio(source: &Path, cases: &[(&str, &str)]) {
    let reference = decode_audio(source);
    assert_eq!(reference.len(), 48000);
    for &(kind, option) in cases {
        let path = result(job(kind, source, option, source.parent().unwrap()).output().unwrap());
        let actual = decode_audio(&path);
        assert_eq!(actual.len(), reference.len(), "{kind}");
        for range in [0..4800, 4800..45600, 45600..48000] {
            let a = &reference[range.clone()];
            let b = &actual[range.clone()];
            let dot = |x: &[f64], y: &[f64]| x.iter().zip(y).map(|(x, y)| x * y).sum::<f64>();
            let correlation = dot(a, b) / (dot(a, a) * dot(b, b)).sqrt();
            assert!(correlation > 0.9, "{kind} {range:?} correlation {correlation}");
        }
    }
}

#[test]
fn media_speed_scales_the_delay_of_either_stream() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    for (stream, filter) in [("v", "-vf"), ("a", "-af")] {
        let shift = if stream == "v" { "setpts=PTS+0.4/TB" } else { "asetpts=PTS+0.4/TB" };
        let name = format!("late-{stream}.mp4");
        generate(root, "color=red:s=64x48:r=25:d=1.6", &[
            "-f", "lavfi", "-i", "sine=f=437:r=48000:d=1.6", filter, shift,
            "-fps_mode", "passthrough", "-c:v", "libx264", "-c:a", "aac", &name,
        ]);
        for (rate, expected) in [("double", 0.2), ("half", 0.8)] {
            let file = result(job("speed", &root.join(&name), rate, root).output().unwrap());
            let bytes = checked(Command::new(tool("ffprobe.exe")).args([
                "-v", "error", "-select_streams", stream, "-show_entries", "stream=start_time",
                "-of", "csv=p=0",
            ]).arg(file).output().unwrap());
            // Allow one video frame or three 1024-sample AAC priming intervals.
            let start: f64 = std::str::from_utf8(&bytes).unwrap().trim().parse().unwrap();
            assert!((start - expected).abs() <= 0.068, "{stream} {rate} {start}");
        }
    }
}

#[test]
fn media_repeat_keeps_audio_before_the_first_picture() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let name = "clip '港 %03d\nline.mp4";
    generate(root, r"aevalsrc=0.25*sin(2*PI*437*t)*between(t\,0.08\,0.32):s=48000:d=2", &[
        "-itsoffset", "0.4", "-f", "lavfi", "-i", "color=red:s=64x48:r=25:d=1.6",
        "-fps_mode", "passthrough", "-c:v", "libx264", "-c:a", "aac", "clip.mp4",
    ]);
    let source = root.join(name);
    fs::rename(root.join("clip.mp4"), &source).unwrap();
    for count in [2, 3, 5] {
        let file = result(job("repeat", &source, &count.to_string(), root).output().unwrap());
        let pcm = decode_audio(&file);
        for index in 0..count {
            let pulse = index * 96_000 + 7200;
            let energy: f64 = pcm[pulse..pulse + 4800].iter().map(|x| x * x).sum();
            assert!(energy > 80., "Missing tone in segment {index} of {count}");
        }
    }
}

#[test]
fn media_frame_uses_the_container_clock_even_on_a_coarse_track() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let stripes = "nullsrc=s=128x72:r=2:d=1,geq=lum='if(N,220,32)':cb=128:cr=128";
    generate(root, stripes, &["-c:v", "mjpeg", "-threads", "1", "two.avi"]);
    // Audio starts half a second before the first video packet.
    generate(root, stripes, &["-f", "lavfi", "-i", "sine=d=1.5:r=48000", "-vf", "setpts=PTS+1",
                              "-c:v", "libx264", "-bf", "0", "-c:a", "aac", "late.ts"]);
    for (name, time, bright) in [
        ("two.avi", "0.499", false), ("two.avi", "0.500", true), ("two.avi", "0.999", true),
        ("late.ts", "0.840", false), ("late.ts", "1.200", true),
    ] {
        let src = root.join(name);
        let path = result(job("frame", &src, time, root).output().unwrap());
        let png = checked(Command::new(ENGINE).args(["--thumbnail-png", "frame"]).arg(src).arg(time).output().unwrap());
        for image in [image::open(path).unwrap(), image::load_from_memory(&png).unwrap()] {
            assert_eq!(image.to_luma8()[(32, 32)][0] > 127, bright, "{name} at {time}");
        }
    }
}

#[test]
fn media_variable_rate_seek_and_transcodes_retain_the_last_frame_duration() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    for (filter, name) in [("color=red:s=64x48:r=30:d=1", "a.mp4"), ("color=blue:s=64x48:r=2:d=2", "b.mp4")] {
        generate(root, filter, &["-c:v", "libx264", "-bf", "0", "-video_track_timescale", "90000", name]);
    }
    fs::write(root.join("parts.txt"), "file a.mp4\nfile b.mp4\n").unwrap();
    checked(ffmpeg().current_dir(root).args(["-f", "concat", "-i", "parts.txt", "-c", "copy", "input.mp4"]).output().unwrap());
    let source = root.join("input.mp4");
    for (time, color) in [("0.999", 0), ("1", 2), ("2.999", 2)] {
        let path = result(job("frame", &source, time, root).output().unwrap());
        let frame = image::open(path).unwrap().to_rgb8();
        assert!(frame[(10, 10)][color] > 240, "{time}");
    }
    assert!(failed(job("frame", &source, "3", root).output().unwrap()).contains("past the end"));
    for (kind, option, duration, count) in [
        ("mute", "", "3.000000", "34"),
        ("mega", "mp4:normal", "3.000000", "34"),
        ("speed", "double", "1.500000", "45"),
        ("speed", "half", "6.000000", "180"),
    ] {
        let path = result(job(kind, &source, option, root).output().unwrap());
        let bytes = checked(Command::new(tool("ffprobe.exe")).args([
            "-v", "error", "-select_streams", "V:0", "-show_entries", "stream=duration,nb_frames",
            "-of", "json",
        ]).arg(path).output().unwrap());
        let data: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(data["streams"][0]["duration"], duration, "{kind} {option}");
        assert_eq!(data["streams"][0]["nb_frames"], count, "{kind} {option}");
    }
    for option in ["ts:normal", "flv:normal"] {
        let path = result(job("mega", &source, option, root).output().unwrap());
        let bytes = checked(Command::new(tool("ffprobe.exe")).args([
            "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0",
        ]).arg(&path).output().unwrap());
        assert_eq!(String::from_utf8(bytes).unwrap().trim(), "3.000000", "{option}");
        for (time, color) in [("0", 0), ("0.5", 0), ("1.5", 2)] {
            let frame = result(job("frame", &path, time, root).output().unwrap());
            assert!(image::open(frame).unwrap().to_rgb8()[(10, 10)][color] > 240, "{option} {time}");
        }
    }
}
