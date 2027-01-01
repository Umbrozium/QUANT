//! Windows shortcuts (.lnk): reading what a shortcut starts, and creating
//! Desktop shortcuts that start a program through isolate, in a profile
//! and/or as administrator, with one double-click.

use std::env;
use std::path::{Path, PathBuf};

use windows::core::{Interface, HSTRING};
use windows::Win32::System::Com::{CoCreateInstance, IPersistFile, CLSCTX_INPROC_SERVER, STGM_READ};
use windows::Win32::UI::Shell::{IShellLinkW, ShellLink};

use crate::isolate::launch::{self, Request}; // from launch.rs: builds the `isolate run …` command line
use crate::isolate::win; // from win.rs: COM setup, Desktop folder, UTF-16 text

/// Longest argument text a shortcut keeps (INFOTIPSIZE in the Windows SDK).
const MAX_SHORTCUT_ARGS: usize = 1024;

/// A Windows shortcut (.lnk) resolved to what it starts.
pub struct Shortcut {
    pub target: PathBuf,
    pub args: String,
    pub cwd: Option<PathBuf>,
}

/// Reads the program, arguments and working folder of shortcut `lnk`.
pub fn read(lnk: &Path) -> Result<Shortcut, String> {
    win::com_init();
    let err = |e: windows::core::Error| format!("cannot read shortcut {}: {}", lnk.display(), e.message());
    unsafe {
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER).map_err(err)?;
        link.cast::<IPersistFile>()
            .map_err(err)?
            .Load(&HSTRING::from(lnk.as_os_str()), STGM_READ)
            .map_err(err)?;
        let mut buf = [0u16; 4096];
        link.GetPath(&mut buf, std::ptr::null_mut(), 0).map_err(err)?;
        let target = win::from_wide(&buf);
        link.GetArguments(&mut buf).map_err(err)?;
        let args = win::from_wide(&buf);
        link.GetWorkingDirectory(&mut buf).map_err(err)?;
        let cwd = win::from_wide(&buf);
        if target.is_empty() {
            return Err(format!("{} does not point to a program", lnk.display()));
        }
        Ok(Shortcut {
            target: PathBuf::from(target),
            args,
            cwd: (!cwd.is_empty()).then(|| PathBuf::from(cwd)),
        })
    }
}

/// Creates (or replaces) a Desktop shortcut that runs `req` through this
/// isolate.exe, named e.g. "Discord (work, admin)". Returns its path.
pub fn create_on_desktop(app_name: &str, req: &Request) -> Result<PathBuf, String> {
    if req.profile.is_none() && !req.admin {
        return Err("a shortcut needs a profile or 'Run as administrator'".into());
    }
    let isolate = env::current_exe().map_err(|e| format!("cannot find isolate.exe: {e}"))?;
    let args = launch::command_line(req, true);
    if args.encode_utf16().count() >= MAX_SHORTCUT_ARGS {
        // Windows would cut the arguments off and the shortcut would start
        // something else than shown (or nothing).
        return Err(format!("the program's arguments are too long for a shortcut (max {MAX_SHORTCUT_ARGS} characters)"));
    }
    let path = free_path(&win::desktop_dir()?, &file_name(app_name, req), &isolate, &args);
    let description = format!("{app_name} started by QUANT");
    write(&path, &isolate, &args, &req.target.exe, &description)?;
    Ok(path)
}

/// `<name>.lnk` in `folder`, or `<name> 2.lnk` and so on when that shortcut
/// starts something else: two programs can have the same name.
fn free_path(folder: &Path, name: &str, isolate: &Path, args: &str) -> PathBuf {
    let is_same = |path: &Path| {
        read(path).is_ok_and(|s| s.args == args && s.target.to_string_lossy().eq_ignore_ascii_case(&isolate.to_string_lossy()))
    };
    let paths = (1..100).map(|n| folder.join(if n == 1 { format!("{name}.lnk") } else { format!("{name} {n}.lnk") }));
    let mut free = paths.filter(|path| !path.exists() || is_same(path));
    free.next().unwrap_or_else(|| folder.join(format!("{name}.lnk")))
}

/// Shortcut file name without ".lnk": app name plus profile and/or "admin",
/// with characters Windows forbids in file names replaced by '_'.
fn file_name(app_name: &str, req: &Request) -> String {
    let mut tags: Vec<&str> = req.profile.into_iter().collect();
    if req.admin {
        tags.push("admin");
    }
    let name = format!("{app_name} ({})", tags.join(", "));
    name.chars()
        .map(|c| if "\\/:*?\"<>|".contains(c) || c.is_control() { '_' } else { c })
        .collect()
}

/// Saves a shortcut at `lnk` that starts `exe` with `args`; the icon is
/// taken from `icon_from` (the program the shortcut is really about).
fn write(lnk: &Path, exe: &Path, args: &str, icon_from: &Path, description: &str) -> Result<(), String> {
    win::com_init();
    let err = |e: windows::core::Error| format!("cannot create shortcut {}: {}", lnk.display(), e.message());
    unsafe {
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER).map_err(err)?;
        link.SetPath(&HSTRING::from(exe.as_os_str())).map_err(err)?;
        link.SetArguments(&HSTRING::from(args)).map_err(err)?;
        link.SetDescription(&HSTRING::from(description)).map_err(err)?;
        link.SetIconLocation(&HSTRING::from(icon_from.as_os_str()), 0).map_err(err)?;
        link.cast::<IPersistFile>()
            .map_err(err)?
            .Save(&HSTRING::from(lnk.as_os_str()), true)
            .map_err(err)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::isolate::launch::Target;

    #[test]
    fn names_say_profile_and_admin_and_are_valid_file_names() {
        let target = Target { exe: PathBuf::from("C:\\a.exe"), args: String::new(), cwd: None };
        let req = Request { target: &target, profile: Some("work"), admin: true };
        assert_eq!(file_name("Disc:ord?", &req), "Disc_ord_ (work, admin)");
        let req = Request { target: &target, profile: None, admin: true };
        assert_eq!(file_name("Claude", &req), "Claude (admin)");
    }

    #[test]
    fn too_long_arguments_are_refused() {
        let target = Target { exe: PathBuf::from(r"C:\a.exe"), args: "x".repeat(2000), cwd: None };
        let req = Request { target: &target, profile: Some("work"), admin: false };
        assert!(create_on_desktop("A", &req).unwrap_err().contains("too long"));
    }

    #[test]
    fn written_shortcut_reads_back() {
        let dir = env::temp_dir().join(format!("isolate-lnk-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let lnk = dir.join("test.lnk");
        let exe = PathBuf::from("C:\\Windows\\System32\\notepad.exe");
        write(&lnk, &exe, "run work \"C:\\My App\\app.exe\"", &exe, "test").unwrap();
        let read_back = read(&lnk).unwrap();
        // The same start replaces its shortcut, another one gets a new name.
        assert_eq!(free_path(&dir, "test", &exe, &read_back.args), lnk);
        assert_eq!(free_path(&dir, "test", &exe, "run work other.exe"), dir.join("test 2.lnk"));
        assert!(read_back.target.to_string_lossy().eq_ignore_ascii_case(&exe.to_string_lossy()));
        assert_eq!(read_back.args, "run work \"C:\\My App\\app.exe\"");
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
