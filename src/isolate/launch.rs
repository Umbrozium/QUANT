//! Starting a program: normally, in a profile, and/or as administrator.

use std::env;
use std::os::windows::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command};

use crate::isolate::profile; // from profile.rs: profile folders and their environment
use crate::isolate::win; // from win.rs: elevation check and UAC start

/// A program to start, as a Start-menu shortcut describes it.
#[derive(Clone, Debug, PartialEq)]
pub struct Target {
    pub exe: PathBuf,
    /// Arguments as one Windows command-line string (as in a shortcut).
    pub args: String,
    pub cwd: Option<PathBuf>,
}

/// What to start and how.
pub struct Request<'a> {
    pub target: &'a Target,
    /// `None` = no isolation (the app uses your normal data and login).
    pub profile: Option<&'a str>,
    pub admin: bool,
}

/// Result of a launch.
#[allow(dead_code)]
pub enum Started {
    Process(Child),
    /// Handed to a new elevated copy of this launcher (UAC prompt).
    Elevated,
}

/// Starts `req`: directly, or through an elevated copy of isolate when
/// administrator rights are needed and this process doesn't have them.
pub fn launch(req: &Request) -> Result<Started, String> {
    if req.admin && !win::is_elevated() {
        // Elevate a copy of this launcher, which then sets up the profile and
        // starts the program. The program inherits the admin rights and the
        // profile environment, which a direct "runas" would not pass on.
        // `--admin` is left out so the copy can never ask for UAC again.
        let me = env::current_exe().map_err(|e| format!("cannot find launcher: {e}"))?;
        win::run_as_admin(&me, &command_line(req, false), None)?;
        return Ok(Started::Elevated);
    }
    let t = req.target;
    command(req)?
        .spawn()
        .map(Started::Process)
        .map_err(|e| spawn_error(t, &e))
}

/// The process to start for `req`, with the environment of its profile, or of
/// the real home when isolate itself runs inside a profile and `req` wants
/// the normal data ("Normal" must not inherit isolate's own profile).
fn command(req: &Request) -> Result<Command, String> {
    let t = req.target;
    let mut cmd = Command::new(&t.exe);
    if !t.args.trim().is_empty() {
        cmd.raw_arg(&t.args);
    }
    let home_vars = match req.profile {
        Some(name) => {
            let dir = profile::dir(&profile::root(), name)?;
            profile::prepare(&dir, &profile::real_home())?;
            profile::env_vars(&dir)
        }
        None if profile::running_in_profile() => profile::env_vars(&profile::real_home()),
        None => Vec::new(),
    };
    if let Some(folder) = start_folder(t, &home_vars) {
        cmd.current_dir(folder);
    }
    cmd.envs(home_vars);
    Ok(cmd)
}

/// Folder the program starts in: the shortcut's, else the program's own.
/// Many shortcuts say `%HOMEDRIVE%%HOMEPATH%`, which means the home the
/// program gets (`home_vars`), not the one of isolate.
fn start_folder(target: &Target, home_vars: &[(&'static str, PathBuf)]) -> Option<PathBuf> {
    let given = target.cwd.clone();
    let expanded = given.as_ref().map(|folder| PathBuf::from(expand_variables(&folder.to_string_lossy(), home_vars)));
    let own = target.exe.parent().map(PathBuf::from);
    [given, expanded, own].into_iter().flatten().find(|folder| folder.is_dir())
}

/// Replaces `%NAME%` in `text` by its value in `home_vars`, else in isolate's
/// own environment; unknown names stay as they are, like Windows does it.
fn expand_variables(text: &str, home_vars: &[(&'static str, PathBuf)]) -> String {
    let value_of = |name: &str| {
        let home_var = home_vars.iter().find(|(key, _)| key.eq_ignore_ascii_case(name));
        let value = home_var.map(|(_, value)| value.clone().into_os_string());
        value.or_else(|| env::var_os(name).filter(|_| !name.is_empty() && !name.contains('=')))
    };
    let mut out = String::new();
    let mut rest = text;
    while let Some((before, after)) = rest.split_once('%') {
        out.push_str(before);
        let variable = after.split_once('%').and_then(|(name, tail)| Some((value_of(name)?, tail)));
        if let Some((value, tail)) = variable {
            out.push_str(&value.to_string_lossy());
            rest = tail;
        } else {
            out.push('%');
            rest = after;
        }
    }
    out + rest
}

/// Readable message for a failed start, with a hint for the common cases.
fn spawn_error(t: &Target, e: &std::io::Error) -> String {
    let hint = match e.raw_os_error() {
        Some(2) | Some(3) => " — the program was moved or uninstalled",
        Some(193) => " — not a Windows program (pick an .exe or a shortcut)",
        Some(740) => " — it needs administrator rights: tick 'Run as administrator'",
        _ => "",
    };
    format!("cannot start {}: {e}{hint}", t.exe.display())
}

/// `isolate run …` arguments that repeat `req`: for the elevated copy of the
/// launcher and for Desktop shortcuts. `with_admin` adds `--admin`.
pub fn command_line(req: &Request, with_admin: bool) -> String {
    let t = req.target;
    let mut parts = vec![crate::isolate::ARGUMENT.to_string(), "run".to_string()];
    if with_admin && req.admin {
        parts.push("--admin".into());
    }
    if let Some(cwd) = &t.cwd {
        parts.push("--cwd".into());
        parts.push(quote(&cwd.display().to_string()));
    }
    if !t.args.is_empty() {
        parts.push("--args".into());
        parts.push(quote(&t.args));
    }
    // The elevated copy doesn't inherit %ISOLATE_HOME%: pass it on.
    if let Some(home) = env::var_os("ISOLATE_HOME").filter(|h| !h.is_empty() && req.profile.is_some()) {
        parts.push("--home".into());
        parts.push(quote(&profile::root_from(&home).display().to_string()));
    }
    let profile = req.profile.unwrap_or("none");
    if profile.starts_with("--") {
        parts.push("--".into()); // a profile name, not an option
    }
    parts.push(quote(profile));
    parts.push(quote(&t.exe.display().to_string()));
    parts.join(" ")
}

/// Quotes one argument so Windows (CommandLineToArgvW) reads it back unchanged.
pub fn quote(arg: &str) -> String {
    if !arg.is_empty() && !arg.contains([' ', '\t', '"']) {
        return arg.to_string();
    }
    let mut out = String::from("\"");
    let mut backslashes = 0;
    for c in arg.chars() {
        match c {
            '\\' => backslashes += 1,
            '"' => {
                out.extend(std::iter::repeat_n('\\', backslashes * 2 + 1));
                out.push('"');
                backslashes = 0;
            }
            _ => {
                out.extend(std::iter::repeat_n('\\', backslashes));
                out.push(c);
                backslashes = 0;
            }
        }
    }
    out.extend(std::iter::repeat_n('\\', backslashes * 2));
    out.push('"');
    out
}

/// Quotes one argument for a batch file (.bat, .cmd). Those are run by cmd.exe,
/// which would treat `&`, `|`, `^`, `%NAME%`, … as commands, not as text. Same
/// rules as Rust's own `Command::arg` uses for batch files.
#[cfg(test)]
pub fn quote_for_batch(arg: &str) -> String {
    let is_plain = |c: char| c.is_alphanumeric() || "\\/:._-".contains(c);
    if !arg.is_empty() && arg.chars().all(is_plain) {
        return arg.to_string();
    }
    let trailing_backslashes = arg.len() - arg.trim_end_matches('\\').len();
    // `%cd:~,%` is always empty; it keeps cmd from reading `%NAME%`.
    let escaped = arg.replace('%', "%%cd:~,%").replace('"', "\"\"");
    format!("\"{escaped}{}\"", "\\".repeat(trailing_backslashes))
}

/// Test helper: splits the arguments of a command line exactly like Windows
/// does for the started program.
#[cfg(test)]
pub fn split(cmdline: &str) -> Vec<String> {
    use windows::core::HSTRING;
    use windows::Win32::Foundation::{HLOCAL, LocalFree};
    use windows::Win32::UI::Shell::CommandLineToArgvW;
    unsafe {
        let mut n = 0;
        let argv = CommandLineToArgvW(&HSTRING::from(format!("x.exe {cmdline}")), &mut n);
        let args = (1..n as usize)
            .map(|i| (*argv.add(i)).to_string().unwrap())
            .collect();
        let _ = LocalFree(Some(HLOCAL(argv as _)));
        args
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quote_roundtrips_through_windows() {
        let cases = ["plain", "", "with space", "C:\\Program Files\\x\\", "say \"hi\"", "a\\\"b", "--processStart Discord.exe"];
        for case in cases {
            assert_eq!(split(&quote(case)), vec![case.to_string()], "case {case:?}");
        }
    }

    #[test]
    fn command_line_roundtrip() {
        let target = Target {
            exe: PathBuf::from("C:\\Users\\user\\AppData\\Local\\Discord\\Update.exe"),
            args: "--processStart \"Discord.exe\"".into(),
            cwd: Some(PathBuf::from("C:\\My Dir\\")),
        };
        let req = Request { target: &target, profile: Some("work"), admin: true };
        // `--home` is only there when ISOLATE_HOME is set for the test run.
        let mut words = split(&command_line(&req, false));
        if let Some(i) = words.iter().position(|w| w == "--home") {
            words.drain(i..i + 2);
        }
        assert_eq!(
            words,
            ["--isolate", "run", "--cwd", "C:\\My Dir\\", "--args", "--processStart \"Discord.exe\"", "work", "C:\\Users\\user\\AppData\\Local\\Discord\\Update.exe"]
        );
        assert_eq!(split(&command_line(&req, true))[2], "--admin");
        let req = Request { target: &target, profile: None, admin: true };
        assert!(split(&command_line(&req, false)).contains(&"none".to_string()));
    }

    #[test]
    fn missing_program_gives_a_hint() {
        let target = Target { exe: PathBuf::from("C:\\nowhere\\gone.exe"), args: String::new(), cwd: None };
        let Err(msg) = launch(&Request { target: &target, profile: None, admin: false }) else {
            panic!("started a missing program");
        };
        assert!(msg.contains("moved or uninstalled"), "{msg}");
    }

    #[test]
    fn start_folder_with_variables_means_the_home_of_the_program() {
        let base = env::temp_dir().join(format!("isolate-cwd-{}", std::process::id()));
        let docs = base.join("My Docs");
        std::fs::create_dir_all(&docs).unwrap();
        let home_vars = [("HOMEDRIVE", base.clone()), ("HOMEPATH", PathBuf::from("\\My Docs"))];
        let windows = win::windows_program("");
        let target = |cwd: &str| Target {
            exe: windows.join("explorer.exe"),
            args: String::new(),
            cwd: Some(PathBuf::from(cwd)),
        };
        assert_eq!(start_folder(&target("%HomeDrive%%HOMEPATH%"), &home_vars), Some(docs));
        assert_eq!(start_folder(&target("%SystemRoot%\\System32"), &[]), Some(windows.join("System32")));
        // Folder is gone: the program's own folder, not wherever isolate runs.
        let own = start_folder(&target("C:\\nowhere\\gone"), &[]).unwrap();
        assert_eq!(own.join("explorer.exe"), target("").exe);
        assert_eq!(expand_variables("100% %no_such% %% %OS", &[]), "100% %no_such% %% %OS");
        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn batch_file_gets_its_arguments_unchanged() {
        let folder = env::temp_dir().join(format!("isolate-batch-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let batch = folder.join("show args.cmd");
        std::fs::write(&batch, "@echo off\r\necho %1\r\n").unwrap();
        for arg in ["plain", "x^y", "p|more", "a&echo", "%OS%", "100%", "a=b,c;d", "(z) !x!", "C:\\a b\\", "q\"&echo injected"] {
            let target = Target { exe: batch.clone(), args: quote_for_batch(arg), cwd: None };
            let output = command(&Request { target: &target, profile: None, admin: false }).unwrap().output().unwrap();
            let seen = String::from_utf8_lossy(&output.stdout).trim().to_string();
            let unquoted = seen.strip_prefix('"').and_then(|s| s.strip_suffix('"')).unwrap_or(&seen);
            let unquoted = if arg.ends_with('\\') { &unquoted[..unquoted.len() - 1] } else { unquoted };
            assert_eq!(unquoted.replace("\"\"", "\""), arg, "cmd saw {seen}");
        }
        std::fs::remove_dir_all(&folder).unwrap();
    }
}
