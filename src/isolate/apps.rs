//! Finds the installed programs, like the Windows Start menu does:
//! Start-menu shortcuts (.lnk) plus everything in `shell:AppsFolder`
//! (Store/MSIX apps such as Claude, system apps).

use std::collections::HashSet;
use std::io::Read;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use crate::isolate::launch::Target; // from launch.rs: a program to start
use crate::isolate::profile; // from profile.rs: the real home folder
use crate::isolate::shortcut; // from shortcut.rs: reads .lnk files
use crate::isolate::win; // from win.rs: full paths of Windows programs

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
/// Longest the program search may take before it is stopped.
const DISCOVER_TIMEOUT: Duration = Duration::from_secs(60);

/// One entry of the launcher's list.
#[derive(Clone, Debug)]
pub struct App {
    pub name: String,
    /// Small grey text under the name (path or "Store app").
    pub detail: String,
    /// Program that can be started directly (needed for profiles and admin).
    pub target: Option<Target>,
    /// Windows AppID, used to start Store/system apps the normal way.
    pub app_id: Option<String>,
    /// What to ask Windows for the icon (file path or `shell:AppsFolder\…`).
    pub icon_source: String,
}

impl App {
    /// True if the app can be started directly, so profiles and admin work.
    pub fn can_isolate(&self) -> bool {
        self.target.is_some()
    }

    /// What to start: the direct program when isolating or elevating,
    /// otherwise the Windows way (via the AppID) if there is one.
    pub fn launch_target(&self, isolate_or_admin: bool) -> Option<Target> {
        match (&self.app_id, isolate_or_admin) {
            (Some(id), false) => Some(Target {
                exe: win::windows_program("explorer.exe"),
                args: format!("shell:AppsFolder\\{id}"),
                cwd: None,
            }),
            _ => self.target.clone(),
        }
    }

    /// A program the user picked or dropped (.exe, .lnk, .bat, …).
    pub fn from_path(path: &Path) -> Result<App, String> {
        let is_lnk = path
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("lnk"));
        let target = if is_lnk {
            let s = shortcut::read(path)?;
            Target { exe: s.target, args: s.args, cwd: s.cwd }
        } else {
            if !path.is_file() {
                return Err(format!("{} is not a file", path.display()));
            }
            Target { exe: path.to_path_buf(), args: String::new(), cwd: None }
        };
        Ok(App {
            name: path
                .file_stem()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_else(|| path.display().to_string()),
            detail: target.exe.display().to_string(),
            target: Some(target),
            app_id: None,
            icon_source: path.display().to_string(),
        })
    }
}

/// Lists installed programs. Takes about a second (runs PowerShell once).
/// PowerShell gets the real home's environment, so your own Start-menu
/// shortcuts are found even when isolate itself runs inside a profile.
pub fn discover() -> Result<Vec<App>, String> {
    // Full path: a powershell.exe next to isolate.exe must never be run.
    let powershell = win::windows_program("System32\\WindowsPowerShell\\v1.0\\powershell.exe");
    let mut cmd = Command::new(powershell);
    cmd.args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand"])
        .arg(encode_command(DISCOVER_SCRIPT))
        .envs(profile::env_vars(&profile::real_home()))
        .creation_flags(CREATE_NO_WINDOW);
    search(cmd, DISCOVER_TIMEOUT)
}

/// Runs the search command and reads its rows; fails if it did not finish,
/// so a killed or crashed search never passes for the full list.
fn search(cmd: Command, limit: Duration) -> Result<Vec<App>, String> {
    let (status, stdout, stderr) = output_with_timeout(cmd, limit)?;
    if !status.success() {
        return Err(format!("the program search stopped before it finished ({status}){}", error_text(&stderr)));
    }
    let apps = parse(&String::from_utf8_lossy(&stdout));
    if apps.is_empty() {
        return Err(format!("no programs found{}", error_text(&stderr)));
    }
    Ok(apps)
}

/// PowerShell's error output as a short ": …" for a message, empty if there
/// is nothing readable (its XML progress records are dropped).
fn error_text(stderr: &[u8]) -> String {
    let text = String::from_utf8_lossy(stderr);
    let text = text.split("#< CLIXML").next().unwrap_or_default().trim();
    if text.is_empty() {
        return String::new();
    }
    format!(": {}", text.chars().take(300).collect::<String>())
}

/// Runs `cmd` and returns how it ended and its (stdout, stderr); stops it after `limit`, so a
/// hanging PowerShell can never leave the launcher loading forever.
fn output_with_timeout(mut cmd: Command, limit: Duration) -> Result<(ExitStatus, Vec<u8>, Vec<u8>), String> {
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("cannot run PowerShell: {e}"))?;
    // Read both pipes on their own threads, so a full pipe can't block the child.
    let read_all = |mut pipe: Box<dyn Read + Send>| {
        thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = pipe.read_to_end(&mut bytes);
            bytes
        })
    };
    let stdout = read_all(Box::new(child.stdout.take().ok_or("no output pipe")?));
    let stderr = read_all(Box::new(child.stderr.take().ok_or("no error pipe")?));
    let started = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if started.elapsed() > limit => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("the program search took longer than {} s and was stopped", limit.as_secs()));
            }
            Ok(None) => thread::sleep(Duration::from_millis(50)),
            Err(e) => return Err(format!("PowerShell failed: {e}")),
        }
    };
    Ok((status, stdout.join().unwrap_or_default(), stderr.join().unwrap_or_default()))
}

/// Turns the script's output into apps, A–Z. Listed once: the same program
/// with the same arguments, and Start-menu entries that only repeat a name.
/// Different programs sharing a name all stay (their detail line differs).
/// Rows: kind, name, exe, args, cwd, app_id, icon_source (tab-separated).
fn parse(text: &str) -> Vec<App> {
    let mut seen_names = HashSet::new();
    let mut seen_programs = HashSet::new();
    let mut apps = Vec::new();
    for line in text.lines() {
        let f: Vec<&str> = line.split('\t').collect();
        let [kind, name, exe, args, cwd, app_id, icon] = f[..] else { continue };
        let name = name.trim();
        if name.is_empty() {
            continue;
        }
        let new_name = seen_names.insert(name.to_lowercase());
        let wanted = match kind {
            // Both Start-menu folders may hold the same shortcut.
            "lnk" => seen_programs.insert((name.to_lowercase(), exe.to_lowercase(), args.to_string())),
            "store" => seen_programs.insert((name.to_lowercase(), app_id.to_lowercase(), String::new())),
            // Windows lists every shortcut a second time as a Start-menu entry.
            _ => new_name,
        };
        if !wanted {
            continue;
        }
        let target = (!exe.is_empty()).then(|| Target {
            exe: PathBuf::from(exe),
            args: args.to_string(),
            cwd: (!cwd.is_empty()).then(|| PathBuf::from(cwd)),
        });
        let detail = match (kind, &target) {
            ("store", Some(_)) => "Store app".to_string(),
            ("store", None) => "Store app · no profiles".to_string(),
            ("shell", _) => "Windows app · no profiles".to_string(),
            (_, Some(t)) => t.exe.display().to_string(),
            (_, None) => "shortcut · no profiles".to_string(),
        };
        apps.push(App {
            name: name.to_string(),
            detail,
            target,
            app_id: (!app_id.is_empty()).then(|| app_id.to_string()),
            icon_source: icon.to_string(),
        });
    }
    apps.sort_by_key(|a| a.name.to_lowercase());
    tell_apart(&mut apps);
    apps
}

/// Same name and same detail line (one program, different arguments): adds
/// the arguments, so the rows can be told apart. `apps` is sorted by name.
fn tell_apart(apps: &mut [App]) {
    let same = |a: &App, b: &App| a.name.eq_ignore_ascii_case(&b.name) && a.detail.eq_ignore_ascii_case(&b.detail);
    let alike: Vec<bool> = apps.iter().map(|a| apps.iter().filter(|b| same(a, b)).count() > 1).collect();
    for (app, alike) in apps.iter_mut().zip(alike) {
        if let Some(t) = app.target.as_ref().filter(|t| alike && !t.args.is_empty()) {
            app.detail = format!("{} {}", app.detail, t.args);
        }
    }
}

/// PowerShell -EncodedCommand wants base64 of UTF-16LE.
fn encode_command(script: &str) -> String {
    const B64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let bytes: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = (chunk[0] as u32) << 16
            | (*chunk.get(1).unwrap_or(&0) as u32) << 8
            | *chunk.get(2).unwrap_or(&0) as u32;
        for i in 0..4 {
            if i <= chunk.len() {
                out.push(B64[(n >> (18 - 6 * i) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// Prints one tab-separated row per Start-menu entry (see `parse`).
const DISCOVER_SCRIPT: &str = r#"
$ErrorActionPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
function Row { ($args | ForEach-Object { "$_" -replace "[`t`r`n]", ' ' }) -join "`t" }

# 1. Start-menu shortcuts (all users + current user)
$sh = New-Object -ComObject WScript.Shell
$dirs = "$env:ProgramData\Microsoft\Windows\Start Menu\Programs", "$env:APPDATA\Microsoft\Windows\Start Menu\Programs"
Get-ChildItem $dirs -Recurse -Filter *.lnk | ForEach-Object {
  if ($_.BaseName -match 'uninstall|deinstall') { return }
  $s = $sh.CreateShortcut($_.FullName)
  $t = $s.TargetPath
  if ($t -like '*.exe' -and $t -notlike '*\Windows\Installer\*') {
    Row 'lnk' $_.BaseName $t $s.Arguments $s.WorkingDirectory '' $_.FullName
  }
}

# 2. Everything else in the Start menu (Store apps, system apps)
$pk = @{}; Get-AppxPackage | ForEach-Object { $pk[$_.PackageFamilyName] = $_ }
Get-StartApps | ForEach-Object {
  $id = $_.AppID; $exe = ''; $kind = 'shell'
  if ($id -like '*!*') {
    $kind = 'store'
    $pfn, $appId = $id.Split('!', 2)
    $p = $pk[$pfn]
    if ($p) {
      $m = [xml](Get-Content -LiteralPath (Join-Path $p.InstallLocation 'AppxManifest.xml') -Raw)
      $app = $m.Package.Applications.Application | Where-Object { $_.Id -eq $appId } | Select-Object -First 1
      $alias = if ($app) { $app.SelectSingleNode(".//*[local-name()='ExecutionAlias']") }
      if ($alias) {
        $path = Join-Path "$env:LOCALAPPDATA\Microsoft\WindowsApps" $alias.Alias
        if (Test-Path -LiteralPath $path) { $exe = $path }
      }
    }
  }
  Row $kind $_.Name $exe '' '' $id "shell:AppsFolder\$id"
}
# Reached the end: anything else counts as an unfinished search.
exit 0
"#;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_rows_and_dedupes_by_name() {
        let text = "lnk\tDiscord\tC:\\D\\Discord.exe\t--processStart Discord.exe\t\t\tC:\\s\\Discord.lnk\n\
                    lnk\tdiscord\tc:\\d\\discord.exe\t--processStart Discord.exe\t\t\tC:\\x.lnk\n\
                    store\tClaude\tC:\\WA\\claude-desktop.exe\t\t\tClaude_x!Claude\tshell:AppsFolder\\Claude_x!Claude\n\
                    shell\tCalculator\t\t\t\tMicrosoft.Calc!App\tshell:AppsFolder\\Microsoft.Calc!App\n\
                    broken line\n";
        let apps = parse(text);
        let names: Vec<_> = apps.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(names, ["Calculator", "Claude", "Discord"]);

        let discord = &apps[2];
        assert_eq!(discord.target.as_ref().unwrap().args, "--processStart Discord.exe");
        assert!(discord.can_isolate());

        let calc = &apps[0];
        assert!(!calc.can_isolate());
        let t = calc.launch_target(false).unwrap();
        assert_eq!(t.args, "shell:AppsFolder\\Microsoft.Calc!App");
        assert!(calc.launch_target(true).is_none());

        // Claude: normal start via AppID, isolated start via its alias.
        let claude = &apps[1];
        let via_shell = claude.launch_target(false).unwrap().exe;
        assert!(via_shell.is_absolute() && via_shell.ends_with("explorer.exe"), "{via_shell:?}");
        assert!(claude.launch_target(true).unwrap().exe.ends_with("claude-desktop.exe"));
    }

    #[test]
    fn slow_programs_are_stopped_and_fast_ones_return_output() {
        let cmd_exe = win::windows_program("System32\\cmd.exe");
        let mut fast = Command::new(&cmd_exe);
        fast.args(["/c", "echo hello"]).creation_flags(CREATE_NO_WINDOW);
        let (_, out, _) = output_with_timeout(fast, Duration::from_secs(10)).unwrap();
        assert!(String::from_utf8_lossy(&out).contains("hello"));

        let mut slow = Command::new(&cmd_exe);
        slow.args(["/c", "ping -n 30 127.0.0.1 >nul"]).creation_flags(CREATE_NO_WINDOW);
        let started = Instant::now();
        assert!(output_with_timeout(slow, Duration::from_millis(500)).unwrap_err().contains("stopped"));
        assert!(started.elapsed() < Duration::from_secs(10));
    }

    #[test]
    fn base64_matches_reference() {
        // "hi" as UTF-16LE = 68 00 69 00 -> "aABpAA=="
        assert_eq!(encode_command("hi"), "aABpAA==");
        assert_eq!(encode_command("abc"), "YQBiAGMA");
    }

    #[test]
    #[ignore] // needs a real Windows desktop; run with `cargo test -- --ignored`
    fn discovers_real_programs() {
        let apps = discover().unwrap();
        assert!(apps.len() > 10, "only {} apps", apps.len());
        for a in apps.iter().filter(|a| a.name.contains("Claude") || a.name.contains("Discord")) {
            println!("{} | isolatable={} | {:?}", a.name, a.can_isolate(), a.target);
        }
    }

    #[test]
    fn different_programs_with_the_same_name_are_all_listed() {
        let text = "lnk\tPython\tC:\\a\\python.exe\t\t\t\tC:\\a.lnk\n\
                    lnk\tPython\tC:\\b\\python.exe\t\t\t\tC:\\b.lnk\n\
                    lnk\tPython\tc:\\A\\PYTHON.EXE\t\t\t\tC:\\c.lnk\n\
                    store\tPython\t\t\t\tPy_x!Python\tshell:AppsFolder\\Py_x!Python\n\
                    shell\tPython\t\t\t\tC:\\a\\python.exe\tshell:AppsFolder\\x\n";
        let details: Vec<_> = parse(text).into_iter().map(|a| a.detail).collect();
        assert_eq!(details, ["C:\\a\\python.exe", "C:\\b\\python.exe", "Store app · no profiles"]);
    }

    #[test]
    fn a_broken_off_search_is_an_error_and_its_message_is_short() {
        let rows = std::env::temp_dir().join(format!("isolate-rows-{}.txt", std::process::id()));
        std::fs::write(&rows, "lnk\tA\tC:\\a.exe\t\t\t\tC:\\a.lnk\r\n").unwrap();
        let run = |tail: &str| {
            let mut c = Command::new(win::windows_program("System32\\cmd.exe"));
            c.raw_arg(format!("/d /c type \"{}\"{tail}", rows.display())).creation_flags(CREATE_NO_WINDOW);
            search(c, Duration::from_secs(10))
        };
        assert_eq!(run("").unwrap().len(), 1);
        let error = run(" & echo broke 1>&2 & exit 3").unwrap_err();
        assert!(error.contains("before it finished") && error.contains("broke"), "{error}");
        std::fs::remove_file(&rows).unwrap();

        assert_eq!(error_text(b"#< CLIXML\r\n<Objs Version=\"1.1\">...</Objs>"), "");
        assert!(error_text(&[b'x'; 5000]).len() < 310);
    }

    #[test]
    fn rows_that_would_look_alike_show_their_arguments() {
        let text = "lnk\tDesk\tC:\\d.exe\t\t\t\tC:\\a.lnk\n\
                    lnk\tDesk\tC:\\d.exe\t--tray\t\t\tC:\\b.lnk\n\
                    lnk\tSolo\tC:\\s.exe\t-x\t\t\tC:\\c.lnk\n";
        let details: Vec<_> = parse(text).into_iter().map(|a| a.detail).collect();
        assert_eq!(details, ["C:\\d.exe", "C:\\d.exe --tray", "C:\\s.exe"]);
    }
}
