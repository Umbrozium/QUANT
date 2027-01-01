// Swift passes each argument separately. Reserve stdout for the result path
// or a structured reply. Never include a pasted URL or QR payload in argv.
#[cfg(target_os = "macos")]
use quant::{
    document,
    engine::{self, Job, Result},
    workshop,
};
#[cfg(target_os = "macos")]
use std::{
    env,
    path::Path,
    process::ExitCode,
    sync::atomic::{AtomicBool, Ordering},
};

#[cfg(target_os = "macos")]
static CANCEL: AtomicBool = AtomicBool::new(false);

#[cfg(target_os = "macos")]
extern "C" fn cancel(_: libc::c_int) {
    // No allocation, locks, I/O or cleanup in a signal handler.
    CANCEL.store(true, Ordering::SeqCst);
}

#[cfg(target_os = "macos")]
fn arguments() -> Result<Vec<String>> {
    env::args_os()
        .skip(1)
        .map(|s| s.into_string().map_err(|_| "Expected UTF-8 arguments.".to_owned()))
        .collect()
}

#[cfg(target_os = "macos")]
fn request(limit: u64) -> Result<Option<String>> {
    use std::io::Read;
    let mut data = Vec::new();
    std::io::stdin().take(limit + 1).read_to_end(&mut data).map_err(engine::err)?;
    Ok(if data.len() as u64 > limit { None } else { String::from_utf8(data).ok() })
}

#[cfg(target_os = "macos")]
fn execute(args: &[String]) -> Result<String> {
    let (json, args) = match args {
        [flag, rest @ ..] if flag == "--json" => (true, rest),
        rest => (false, rest),
    };
    match args {
        [arg] if arg == "--version" => {
            return Ok(format!("quant-mac-engine {}", env!("CARGO_PKG_VERSION")));
        }
        [flag] if flag == "--tune-narration" => {
            let input = request(16 * 1024)?.ok_or("Invalid narration measurement.")?;
            return engine::tune_narration(&input);
        }
        [flag] if flag == "--clean-narration" => {
            let input = request(8192)?.ok_or("Invalid narration request.")?;
            return engine::clean_narration(&input, &CANCEL);
        }
        [flag, kind, source, option] if matches!(flag.as_str(), "--thumbnail" | "--thumbnail-png") => {
            // Replace this process so Swift can cancel FFmpeg directly and
            // receive image bytes on the same descriptor without a temp file.
            use std::os::unix::process::CommandExt;
            let mut command = engine::thumbnail_command(kind, Path::new(source), option, flag == "--thumbnail-png")?;
            return Err(engine::err(command.exec()));
        }
        [flag, kind, option] if flag == "--download-plan" => {
            let Some(source) = request(8192)? else { return Ok("null".into()) };
            return engine::download_plan(&Job { kind: kind.clone(), source, option: option.clone() });
        }
        [flag] if flag == "--qr-modules" => {
            // At most a 177 × 177 grid without borders. Share the encoder
            // with file exports and keep the preview independent of PNG scale.
            let Some(code) = request(5596)?.and_then(|s| engine::qr_symbol(&s).ok()) else {
                return Ok("null".into());
            };
            let mut reply = format!("{}\n", code.width());
            reply.extend(code.into_colors().into_iter().map(|pixel| {
                if pixel == qrcode::Color::Dark { '1' } else { '0' }
            }));
            return Ok(reply);
        }
        [flag, name] if flag == "--check" && name == "voicesplit" => {
            workshop::check_local_models()?;
            return Ok("ready".into());
        }
        _ => {}
    }
    let [kind, source, option, folder] = args else {
        return Err("Usage: quant-mac-engine [--json] <id> <source> <option> <outputdir>".into());
    };
    if folder.is_empty() {
        return Err("Choose an output folder.".into());
    }
    let output = std::path::absolute(folder).map_err(engine::err)?;
    let source = if engine::takes_file(kind) {
        let path = std::path::absolute(source).map_err(engine::err)?;
        if !path.is_file() {
            return Err("Choose an existing local file.".into());
        }
        path.into_os_string()
            .into_string()
            .map_err(|_| "Expected a UTF-8 path.")?
    } else {
        source.clone()
    };
    let paths = if kind == "voicesplit" {
        let src = Path::new(&source);
        if !matches!(option.as_str(), "2" | "3") {
            return Err("Choose two or three tracks.".into());
        }
        let cache = workshop::local_model_cache();
        workshop::separate(src, &output, &cache, option == "3", &CANCEL)?
    } else {
        let job = Job {
            kind: kind.clone(),
            source,
            option: option.clone(),
        };
        if json {
            engine::process_many(job, &output, &CANCEL)?
        } else {
            vec![engine::process(job, &output, &CANCEL)?]
        }
    };
    if json {
        serde_json::to_string(&paths).map_err(engine::err)
    } else {
        paths.first()
            .and_then(|p| p.to_str())
            .map(str::to_owned)
            .ok_or_else(|| "No output file was created.".to_owned())
    }
}

#[cfg(target_os = "macos")]
fn main() -> ExitCode {
    // Disable startup telemetry before ORT creates its environment.
    // SAFETY: this is the first action in the single-threaded helper,
    // before installing signal handlers, spawning work or loading ORT.
    unsafe { env::set_var("ORT_DISABLE_TELEMETRY", "1") };
    // Let the engine reap the running process group and drop its temporary
    // directory when Foundation.Process.terminate() sends SIGTERM.
    for signal in [libc::SIGINT, libc::SIGTERM] {
        // SAFETY: cancel has a C-compatible signature and uses an atomic only.
        if unsafe { libc::signal(signal, cancel as *const () as libc::sighandler_t) } == libc::SIG_ERR {
            eprintln!("Could not install cancellation handler.");
            return ExitCode::FAILURE;
        }
    }
    match arguments().and_then(|args| execute(&args)) {
        Ok(result) => {
            println!("{result}");
            ExitCode::SUCCESS
        }
        Err(error) => {
            let message = match error.as_str() {
                "fit-limit" => "The file cannot fit this size. Choose a larger limit.".into(),
                "unmeasured-loudness" => "Could not measure loudness. Choose a longer recording with audible sound.".into(),
                "clean-unavailable" => "A clean copy is unavailable for this clip.".into(),
                "paper-poppler" => "PDF rendering needs Poppler (pdftoppm).".into(),
                "paper-tesseract" => "Scanned PDF text recognition needs Tesseract.".into(),
                "Vyber existující místní soubor." => "Choose an existing local file.".into(),
                _ => document::explain(true, &error)
                    .map(str::to_owned)
                    .unwrap_or_else(|| engine::english(&error)),
            };
            eprintln!("{message}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
#[test]
fn cli_results_are_absolute_and_do_not_replace_existing_files() {
    let scratch = tempfile::tempdir().unwrap();
    let output = scratch.path().join("Ü & spaces");
    let mut args = vec![
        "qr".into(),
        "plain text".into(),
        "".into(),
        output.to_str().unwrap().into(),
    ];
    let first = execute(&args).unwrap();
    assert!(Path::new(&first).is_absolute());
    args.insert(0, "--json".into());
    let paths: Vec<String> = serde_json::from_str(&execute(&args).unwrap()).unwrap();
    assert_eq!(paths.len(), 1);
    assert_ne!(paths[0], first);
    assert!(Path::new(&first).is_file() && Path::new(&paths[0]).is_file());
    assert!(execute(&[]).is_err());
}

#[cfg(not(target_os = "macos"))]
fn main() {
    eprintln!("quant-mac-engine requires macOS.");
    std::process::exit(1);
}
