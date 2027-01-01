//! Profiles: one folder per isolated identity.
//!
//! Windows apps (Electron/Chromium apps such as Discord or Claude included)
//! find AppData through the known-folder API, which expands `%USERPROFILE%`.
//! So a profile redirects USERPROFILE (plus APPDATA, LOCALAPPDATA, TEMP, TMP)
//! into its own folder, and links the user's real folders (Documents,
//! Desktop, Downloads, …) into it, so the app still sees all your files.
//! Only AppData — settings, cache and logins — is separate.

use std::env;
use std::fs;
use std::io::ErrorKind;
use std::os::windows::fs::{FileTypeExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

use windows::Win32::Storage::FileSystem::{
    FILE_ATTRIBUTE_HIDDEN, FILE_ATTRIBUTE_SYSTEM, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
    FILE_SHARE_READ,
};

use crate::isolate::junction; // from junction.rs: creates directory junctions
use crate::isolate::win; // from win.rs: asks Windows for the real home folder

/// Windows device names that can't be used as folder names.
const RESERVED_NAMES: [&str; 4] = ["con", "prn", "aux", "nul"];

/// Sub-path of a home folder where Windows keeps the Store apps' execution
/// aliases (`claude-desktop.exe`, `claude-ssh-askpass.exe`, ...).
const STORE_ALIASES: [&str; 4] = ["AppData", "Local", "Microsoft", "WindowsApps"];

/// The user's real home folder (e.g. `C:\Users\user`), also when isolate itself
/// runs inside a profile: Windows is asked first, `%USERPROFILE%` is only the
/// fallback, because a profile redirects it.
pub fn real_home() -> PathBuf {
    win::real_home_dir()
        .or_else(|| env::var_os("USERPROFILE").map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from("."))
}

/// True when this process itself was started in a profile (its
/// `%USERPROFILE%` is not the real home folder, or missing).
pub fn running_in_profile() -> bool {
    let current = env::var_os("USERPROFILE").map(PathBuf::from);
    current.is_none_or(|c| !same_path(&c, &real_home()))
}

/// Compares two paths the Windows way (case-insensitive, `\` = `/`).
fn same_path(a: &Path, b: &Path) -> bool {
    comparable(a) == comparable(b)
}

/// True if `path` is `folder` or somewhere below it, compared the Windows way.
fn is_inside(path: &Path, folder: &Path) -> bool {
    Path::new(&comparable(path)).starts_with(comparable(folder))
}

/// Path text in one spelling: lower case, only `\`, none at the end.
fn comparable(path: &Path) -> String {
    path.to_string_lossy().replace('/', "\\").trim_end_matches('\\').to_lowercase()
}

/// True if `path` itself is a link (junction or symbolic link).
fn is_link(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_symlink())
}

/// Where all profiles live: `%ISOLATE_HOME%` or `<real home>\.isolate\profiles`.
pub fn root() -> PathBuf {
    match env::var_os("ISOLATE_HOME") {
        Some(p) if !p.is_empty() => root_from(&p),
        _ => real_home().join(".isolate").join("profiles"),
    }
}

/// The profiles folder `%ISOLATE_HOME%` names, made absolute, so a relative
/// value means the same folder for the elevated copy and for shortcuts.
pub fn root_from(isolate_home: &std::ffi::OsStr) -> PathBuf {
    let path = PathBuf::from(isolate_home);
    std::path::absolute(&path).unwrap_or(path)
}

/// Folder of profile `name`. Names may only contain letters, digits, '-'
/// and '_', so a profile can never point outside the profiles folder.
pub fn dir(root: &Path, name: &str) -> Result<PathBuf, String> {
    let valid = !name.is_empty()
        && name.len() <= 64
        && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
    if !valid {
        return Err(format!(
            "invalid profile name '{name}' (use letters, digits, '-' or '_', max 64)"
        ));
    }
    if name.eq_ignore_ascii_case("none") {
        return Err("'none' is reserved (it means: no isolation)".into());
    }
    if is_device_name(name) {
        return Err(format!("'{name}' is a Windows device name and can't be a folder"));
    }
    Ok(root.join(name))
}

/// True for CON, PRN, AUX, NUL, COM0–9 and LPT0–9 (any case).
fn is_device_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    if RESERVED_NAMES.contains(&lower.as_str()) {
        return true;
    }
    let numbered = lower.strip_prefix("com").or_else(|| lower.strip_prefix("lpt"));
    numbered.is_some_and(|n| n.len() == 1 && n.as_bytes()[0].is_ascii_digit())
}

/// Names of all profiles in `root`, sorted A–Z (empty if there are none).
pub fn list(root: &Path) -> Vec<String> {
    let mut names: Vec<String> = fs::read_dir(root)
        .map(|entries| {
            entries
                .filter_map(Result::ok)
                .filter(|e| e.path().is_dir())
                .filter_map(|e| e.file_name().into_string().ok())
                .filter(|n| dir(root, n).is_ok())
                .collect()
        })
        .unwrap_or_default();
    names.sort_by_key(|n| n.to_lowercase());
    names
}

/// Environment variables that point a program's home and AppData at `home`
/// (a profile folder, or the real home to undo a profile).
pub fn env_vars(home: &Path) -> Vec<(&'static str, PathBuf)> {
    let temp = home.join("AppData").join("Local").join("Temp");
    let mut vars = vec![
        ("USERPROFILE", home.to_path_buf()),
        ("APPDATA", home.join("AppData").join("Roaming")),
        ("LOCALAPPDATA", home.join("AppData").join("Local")),
        ("TEMP", temp.clone()),
        ("TMP", temp),
    ];
    // Older tools (git, Java, scripts) build the home from HOMEDRIVE + HOMEPATH.
    if let Some((drive, rest)) = split_drive(home) {
        vars.push(("HOMEDRIVE", PathBuf::from(drive)));
        vars.push(("HOMEPATH", PathBuf::from(rest)));
    }
    vars
}

/// Splits `C:\Users\user` into ("C:", "\Users\user"); `None` for other paths.
fn split_drive(path: &Path) -> Option<(String, String)> {
    let text = path.to_str()?;
    let bytes = text.as_bytes();
    if bytes.len() < 2 || !bytes[0].is_ascii_alphabetic() || bytes[1] != b':' {
        return None;
    }
    let rest = &text[2..];
    Some((text[..2].to_string(), if rest.is_empty() { "\\".into() } else { rest.into() }))
}

/// Gets profile `dir` ready for a launch: creates its AppData folders, links
/// the real home folders into it (new ones too) and removes links to real
/// folders that no longer exist. Safe to run before every launch, also by
/// several launches of the same profile at the same time.
pub fn prepare(dir: &Path, real_home: &Path) -> Result<(), String> {
    refuse_redirected_profile(dir)?;
    for (key, path) in env_vars(dir) {
        if key != "HOMEDRIVE" && key != "HOMEPATH" {
            fs::create_dir_all(&path).map_err(|e| format!("cannot create {}: {e}", path.display()))?;
        }
    }
    remove_dangling_links(dir, real_home);
    for (link, target) in folders_to_link(dir, real_home) {
        link_if_missing(&link, &target)?;
    }
    link_store_aliases(dir, real_home)
}

/// Makes `link` a junction to `target` unless something is already there.
/// An empty folder there is a link another launch is just making, or one that
/// a crash left half-made: finish it, so the app never saves files into a
/// "Documents" that is not the real one (and is lost with the profile).
fn link_if_missing(link: &Path, target: &Path) -> Result<(), String> {
    if fs::symlink_metadata(link).is_err() {
        let Err(error) = junction::create(link, target) else { return Ok(()) };
        if fs::symlink_metadata(link).is_err() {
            return Err(error); // nothing there: the failure was our own, not a lost race
        }
    }
    let is_empty_folder = !is_link(link) && fs::read_dir(link).is_ok_and(|mut entries| entries.next().is_none());
    if is_empty_folder {
        // Best effort: if it got content meanwhile, it is the profile's own folder.
        let _ = junction::convert_empty_folder(link, target);
    }
    Ok(())
}

/// Refuses a profile whose own folder or AppData folders are links: those
/// would make the launcher (maybe running as administrator) create folders
/// and links somewhere else, e.g. in C:\Windows.
fn refuse_redirected_profile(dir: &Path) -> Result<(), String> {
    let appdata = dir.join("AppData");
    let local = appdata.join("Local");
    let own_folders = [dir.to_path_buf(), appdata.clone(), local.clone(), appdata.join("Roaming"), local.join("Temp")];
    for folder in own_folders {
        if is_link(&folder) {
            return Err(format!("{} is a link to another folder; refusing to use this profile", folder.display()));
        }
    }
    Ok(())
}

/// Home sub-path of the Store-alias folder (see `STORE_ALIASES`).
fn store_aliases(home: &Path) -> PathBuf {
    STORE_ALIASES.iter().fold(home.to_path_buf(), |path, part| path.join(part))
}

/// Links the real Store-alias folder into the profile. Store apps look their
/// own helper programs up there through `%LOCALAPPDATA%`; without the link
/// they fall back to the package path, which other programs may not start
/// (Claude: "this computer won't start Claude's SSH sign-in helper").
fn link_store_aliases(dir: &Path, real_home: &Path) -> Result<(), String> {
    let target = store_aliases(real_home);
    let link = store_aliases(dir);
    let parent = link.parent().unwrap_or(dir);
    // A `Microsoft` folder that is a link belongs to someone else: add nothing there.
    if !target.is_dir() || is_link(parent) {
        return Ok(());
    }
    fs::create_dir_all(parent).map_err(|e| format!("cannot create {}: {e}", parent.display()))?;
    link_if_missing(&link, &target)
}

/// Real home sub-folders that get a link inside the profile: everything
/// except AppData (that is what we isolate), Windows' legacy "My Documents"-
/// style junctions and the folder holding the profiles. Links the user made
/// (e.g. Documents moved to D:) count as folders: without them the app would
/// save into a new Documents inside the profile, which is lost with it.
fn folders_to_link(dir: &Path, real_home: &Path) -> Vec<(PathBuf, PathBuf)> {
    let Ok(entries) = fs::read_dir(real_home) else {
        return Vec::new();
    };
    let profiles = dir.parent().unwrap_or(dir);
    entries
        .filter_map(Result::ok)
        .filter(|e| {
            let Ok(meta) = fs::symlink_metadata(e.path()) else { return false };
            (meta.is_dir() || meta.file_type().is_symlink_dir())
                && !is_legacy_junction(&meta)
                && !e.file_name().eq_ignore_ascii_case("AppData")
                && !is_inside(profiles, &e.path())
        })
        .map(|e| (dir.join(e.file_name()), e.path()))
        .collect()
}

/// True for the hidden system junctions Windows keeps for old programs.
fn is_legacy_junction(meta: &fs::Metadata) -> bool {
    let hidden_system = FILE_ATTRIBUTE_HIDDEN.0 | FILE_ATTRIBUTE_SYSTEM.0;
    meta.file_type().is_symlink() && meta.file_attributes() & hidden_system == hidden_system
}

/// Removes links at the top of the profile whose real folder in `real_home`
/// was deleted or renamed, so the app doesn't see broken folders.
/// Best effort: a link that can't be removed now is tried again next launch.
fn remove_dangling_links(dir: &Path, real_home: &Path) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for path in entries.filter_map(Result::ok).map(|e| e.path()) {
        if !is_link(&path) {
            continue;
        }
        let Ok(target) = fs::read_link(&path) else { continue };
        // Looks only at the folder in the home itself: if that is a link to an
        // unplugged drive or an offline server, it still exists.
        let is_gone = fs::symlink_metadata(&target).is_err_and(|e| e.kind() == ErrorKind::NotFound);
        if is_inside(&target, real_home) && is_gone {
            let _ = fs::remove_dir(&path);
        }
    }
}

/// Deletes a profile. Links are removed as links: the real folders they
/// point to (Documents, Desktop, …) are never touched.
///
/// The folder is renamed first. Windows refuses that while a program has
/// anything open in it, so a profile in use stays complete instead of losing
/// half its files, and no launch can use it while it is being deleted.
pub fn remove(root: &Path, name: &str) -> Result<(), String> {
    let dir = dir(root, name)?;
    // '.' is not allowed in profile names, so this is never listed or launched.
    let doomed = root.join(format!(".deleting-{name}"));
    let has_leftover = fs::symlink_metadata(&doomed).is_ok();
    if has_leftover {
        delete_folder(&doomed)?; // an earlier delete was interrupted
    }
    let is_folder = fs::symlink_metadata(&dir).is_ok_and(|m| m.is_dir() || m.file_type().is_symlink());
    if !is_folder {
        return if has_leftover { Ok(()) } else { Err(format!("profile '{name}' does not exist")) };
    }
    rename_when_free(&dir, &doomed).map_err(|e| {
        format!("cannot delete {}: {e} (is a program still running in it?) Nothing was deleted.", dir.display())
    })?;
    delete_folder(&doomed)
}

/// Renames a folder; tries again for ~0.5 s because a virus scanner or the
/// search index may have a file in it open for a moment.
fn rename_when_free(from: &Path, to: &Path) -> std::io::Result<()> {
    for _ in 0..10 {
        match fs::rename(from, to) {
            Err(e) if e.kind() != ErrorKind::NotFound => std::thread::sleep(std::time::Duration::from_millis(50)),
            result => return result,
        }
    }
    fs::rename(from, to)
}

/// Deletes `dir` with everything in it; of links (also `dir` itself) only
/// the link, never walking into the folder it points to.
fn delete_folder(dir: &Path) -> Result<(), String> {
    if is_link(dir) {
        return remove_link(dir);
    }
    // Remove the links first, explicitly, so nothing can ever follow them.
    remove_links(dir)?;
    fs::remove_dir_all(dir).map_err(|e| format!("cannot delete everything in {}: {e}", dir.display()))
}

/// Removes every link below `dir` as a link, at any depth, without entering
/// it. Besides the links made by `prepare` this covers links added by hand,
/// e.g. a profile's `Claude\claude-code-sessions` pointing at the normal one.
fn remove_links(dir: &Path) -> Result<(), String> {
    // The folders being walked, outermost first (a list instead of recursion:
    // very deep folders would overflow the stack).
    let mut open_folders = vec![open_real_folder(dir)?];
    while let Some((_pin, entries)) = open_folders.last_mut() {
        let Some(entry) = entries.next() else {
            open_folders.pop();
            continue;
        };
        let Ok(path) = entry.map(|e| e.path()) else { continue };
        let Ok(meta) = fs::symlink_metadata(&path) else { continue };
        if meta.file_type().is_symlink() {
            remove_link(&path)?;
        } else if meta.is_dir() {
            open_folders.push(open_real_folder(&path)?);
        }
    }
    Ok(())
}

/// Opens folder `dir` for walking, refusing links. While the returned file is
/// open, nobody can delete, rename or replace the folder (or one above it),
/// so it can't be swapped for a link to a real folder in the meantime.
fn open_real_folder(dir: &Path) -> Result<(fs::File, fs::ReadDir), String> {
    let fail = |e: std::io::Error| format!("cannot read {}: {e}", dir.display());
    let pin = fs::OpenOptions::new()
        .read(true)
        .share_mode(FILE_SHARE_READ.0)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS.0 | FILE_FLAG_OPEN_REPARSE_POINT.0)
        .open(dir)
        .map_err(fail)?;
    if pin.metadata().map_err(fail)?.file_type().is_symlink() {
        return Err(format!("{} was replaced by a link while deleting; try again", dir.display()));
    }
    Ok((pin, fs::read_dir(dir).map_err(fail)?))
}

/// Removes the link `path` (to a folder or a file), also a read-only one.
fn remove_link(path: &Path) -> Result<(), String> {
    let remove = || fs::remove_dir(path).or_else(|_| fs::remove_file(path));
    remove()
        .or_else(|_| {
            // Windows changes the attributes of the link, not of its target.
            let mut permissions = fs::symlink_metadata(path)?.permissions();
            permissions.set_readonly(false);
            fs::set_permissions(path, permissions)?;
            remove()
        })
        // Already gone (deleted twice at the same time) is as good as removed.
        .or_else(|e| if e.kind() == ErrorKind::NotFound { Ok(()) } else { Err(e) })
        .map_err(|e| format!("cannot remove link {}: {e}", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Fresh, empty temporary folder for one test.
    fn temp(name: &str) -> PathBuf {
        let p = env::temp_dir().join(format!("isolate-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        p
    }

    #[test]
    fn rejects_bad_names() {
        let root = Path::new("C:\\root");
        for bad in ["", "..", "a/b", "a\\b", "..\\x", "C:", "na me", "none", "NONE", "con", "Nul", "COM1", "lpt9", &"x".repeat(65)] {
            assert!(dir(root, bad).is_err(), "accepted {bad:?}");
        }
        for good in ["work_2-alt", "console", "com10", "lpt"] {
            assert_eq!(dir(root, good).unwrap(), root.join(good));
        }
    }

    #[test]
    fn env_points_into_profile() {
        let d = Path::new("C:\\p\\work");
        let vars = env_vars(d);
        for key in ["USERPROFILE", "APPDATA", "LOCALAPPDATA", "TEMP", "TMP"] {
            let v = &vars.iter().find(|(k, _)| *k == key).unwrap().1;
            assert!(v.starts_with(d), "{key} outside profile");
        }
    }

    #[test]
    fn real_home_ignores_redirected_userprofile() {
        // Tests may run inside a profile (USERPROFILE redirected): the real
        // home must still be the real one, never a folder inside `.isolate`.
        let home = real_home();
        assert!(home.is_dir(), "{} missing", home.display());
        assert!(!home.to_string_lossy().contains(".isolate"), "got {}", home.display());
        assert!(root().starts_with(&home) || env::var_os("ISOLATE_HOME").is_some());
    }

    #[test]
    fn same_path_ignores_case_and_slashes() {
        assert!(same_path(Path::new("C:\\Users\\User\\"), Path::new("c:/users/user")));
        assert!(!same_path(Path::new("C:\\Users\\User"), Path::new("C:\\Users\\User2")));
    }

    #[test]
    fn links_real_folders_and_remove_keeps_them() {
        let base = temp("links");
        let home = base.join("home");
        fs::create_dir_all(home.join("Documents")).unwrap();
        fs::create_dir_all(home.join("AppData").join("Roaming")).unwrap();
        fs::write(home.join("Documents").join("keep.txt"), b"precious").unwrap();
        fs::write(home.join("file.txt"), b"x").unwrap();
        let root = base.join("profiles");
        let profile = dir(&root, "p1").unwrap();

        prepare(&profile, &home).unwrap();
        prepare(&profile, &home).unwrap(); // second launch: links already exist
        // App sees the real document through the link …
        assert_eq!(fs::read(profile.join("Documents").join("keep.txt")).unwrap(), b"precious");
        // … but gets its own, empty AppData.
        assert!(!profile.join("AppData").join("Roaming").join("x").exists());
        assert!(fs::symlink_metadata(profile.join("AppData")).unwrap().is_dir());
        assert!(!fs::symlink_metadata(profile.join("AppData")).unwrap().file_type().is_symlink());
        assert_eq!(list(&root), vec!["p1".to_string()]);

        remove(&root, "p1").unwrap();
        assert!(!profile.exists());
        assert_eq!(fs::read(home.join("Documents").join("keep.txt")).unwrap(), b"precious");
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn deleted_and_new_home_folders_are_followed() {
        let base = temp("follow");
        let home = base.join("home");
        fs::create_dir_all(home.join("Old")).unwrap();
        let root = base.join("profiles");
        let profile = dir(&root, "p1").unwrap();
        prepare(&profile, &home).unwrap();
        assert!(profile.join("Old").exists());

        fs::remove_dir(home.join("Old")).unwrap();
        fs::create_dir_all(home.join("New")).unwrap();
        prepare(&profile, &home).unwrap();
        assert!(fs::symlink_metadata(profile.join("Old")).is_err(), "dangling link kept");
        assert!(profile.join("New").is_dir(), "new folder not linked");
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn store_aliases_are_linked_and_remove_keeps_them() {
        let base = temp("aliases");
        let home = base.join("home");
        let real_aliases = store_aliases(&home);
        fs::create_dir_all(&real_aliases).unwrap();
        fs::write(real_aliases.join("app-helper.exe"), b"alias").unwrap();
        let root = base.join("profiles");
        let profile = dir(&root, "p1").unwrap();

        prepare(&profile, &home).unwrap();
        prepare(&profile, &home).unwrap(); // second launch: link already exists
        // The app finds its helper through the profile's LOCALAPPDATA ...
        let local = env_vars(&profile).into_iter().find(|(k, _)| *k == "LOCALAPPDATA").unwrap().1;
        let seen = local.join("Microsoft").join("WindowsApps").join("app-helper.exe");
        assert_eq!(fs::read(seen).unwrap(), b"alias");
        // ... while the rest of the profile's AppData stays its own.
        assert!(!fs::symlink_metadata(local.join("Microsoft")).unwrap().file_type().is_symlink());

        remove(&root, "p1").unwrap();
        assert!(!profile.exists());
        assert_eq!(fs::read(real_aliases.join("app-helper.exe")).unwrap(), b"alias");
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn remove_keeps_targets_of_links_added_by_hand() {
        let base = temp("deep-link");
        let home = base.join("home");
        let shared = base.join("shared-sessions");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir_all(&shared).unwrap();
        fs::write(shared.join("session.json"), b"chat").unwrap();
        let root = base.join("profiles");
        let profile = dir(&root, "p1").unwrap();
        prepare(&profile, &home).unwrap();
        let app_data = profile.join("AppData").join("Roaming").join("App");
        fs::create_dir_all(&app_data).unwrap();
        junction::create(&app_data.join("sessions"), &shared).unwrap();

        remove(&root, "p1").unwrap();
        assert!(!profile.exists());
        assert_eq!(fs::read(shared.join("session.json")).unwrap(), b"chat");
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn home_drive_and_path_follow_the_home() {
        let vars = env_vars(Path::new("C:\\p\\work"));
        let get = |k: &str| vars.iter().find(|(key, _)| *key == k).map(|(_, v)| v.clone());
        assert_eq!(get("HOMEDRIVE"), Some(PathBuf::from("C:")));
        assert_eq!(get("HOMEPATH"), Some(PathBuf::from("\\p\\work")));
        assert_eq!(split_drive(Path::new("D:")), Some(("D:".into(), "\\".into())));
        assert!(split_drive(Path::new("\\\\server\\share")).is_none());
    }

    #[test]
    fn stress_many_launches_prepare_the_same_new_profile_at_once() {
        let base = temp("race");
        let home = base.join("home");
        for i in 0..40 {
            fs::create_dir_all(home.join(format!("Folder{i}"))).unwrap();
        }
        fs::create_dir_all(store_aliases(&home)).unwrap();
        let profile = dir(&base.join("profiles"), "p1").unwrap();
        let results: Vec<Result<(), String>> = std::thread::scope(|s| {
            let handles: Vec<_> = (0..24).map(|_| s.spawn(|| prepare(&profile, &home))).collect();
            handles.into_iter().map(|h| h.join().unwrap()).collect()
        });
        for r in &results {
            assert!(r.is_ok(), "{r:?}");
        }
        for i in 0..40 {
            assert!(profile.join(format!("Folder{i}")).is_dir());
        }
        remove(&base.join("profiles"), "p1").unwrap();
        assert_eq!(fs::read_dir(&home).unwrap().count(), 41, "real folders touched");
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn refuses_profiles_that_are_links_and_removes_only_the_link() {
        let base = temp("planted");
        let home = base.join("home");
        let elsewhere = base.join("elsewhere");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir_all(elsewhere.join("AppData")).unwrap();
        fs::write(elsewhere.join("AppData").join("important.txt"), b"keep").unwrap();
        let root = base.join("profiles");
        fs::create_dir_all(&root).unwrap();

        // Profile folder itself is a link to somewhere else.
        let profile = dir(&root, "evil").unwrap();
        junction::create(&profile, &elsewhere).unwrap();
        assert!(prepare(&profile, &home).unwrap_err().contains("refusing"));
        remove(&root, "evil").unwrap();
        assert!(fs::symlink_metadata(&profile).is_err());
        assert_eq!(fs::read(elsewhere.join("AppData").join("important.txt")).unwrap(), b"keep");

        // Profile's AppData is a link.
        let profile = dir(&root, "evil2").unwrap();
        fs::create_dir_all(&profile).unwrap();
        junction::create(&profile.join("AppData"), &elsewhere.join("AppData")).unwrap();
        assert!(prepare(&profile, &home).is_err());
        remove(&root, "evil2").unwrap();
        assert_eq!(fs::read(elsewhere.join("AppData").join("important.txt")).unwrap(), b"keep");
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn stress_random_names_never_leave_the_profiles_folder() {
        let root = Path::new("C:\\root");
        let alphabet: Vec<char> = "aZ09-_./\\: %*?\"<>|\u{0}\u{e9}\u{202e}COMLPTNUL".chars().collect();
        let mut seed = 0x2545_F491_4F6C_DD1Du64;
        for _ in 0..20_000 {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            let len = (seed % 9) as usize;
            let name: String = (0..len).map(|i| alphabet[((seed >> (i * 5)) % alphabet.len() as u64) as usize]).collect();
            if let Ok(path) = dir(root, &name) {
                assert_eq!(path.parent(), Some(root), "{name:?} escaped");
                assert_eq!(path.file_name().unwrap().to_str(), Some(name.as_str()));
            }
        }
    }

    #[test]
    fn profiles_folder_inside_home_is_not_linked() {
        let base = temp("nested");
        let home = base.clone();
        fs::create_dir_all(home.join("Music")).unwrap();
        let root = home.join(".isolate").join("profiles");
        let profile = dir(&root, "p").unwrap();
        let linked: Vec<_> = folders_to_link(&profile, &home).into_iter().map(|(_, t)| t).collect();
        assert!(linked.contains(&home.join("Music")));
        assert!(!linked.iter().any(|t| t.ends_with(".isolate")));
        fs::remove_dir_all(&base).unwrap();
    }

    /// Fake home with one document, and a profiles folder next to it.
    fn fake_home(base: &Path) -> (PathBuf, PathBuf) {
        let home = base.join("home");
        fs::create_dir_all(home.join("Documents")).unwrap();
        fs::write(home.join("Documents").join("keep.txt"), b"precious").unwrap();
        (home, base.join("profiles"))
    }

    #[test]
    fn link_left_half_made_by_a_crash_is_finished() {
        let base = temp("half-made");
        let (home, root) = fake_home(&base);
        fs::create_dir_all(home.join("Music")).unwrap();
        let profile = dir(&root, "p1").unwrap();
        // Crash between creating the folder and making it a link.
        fs::create_dir_all(profile.join("Documents")).unwrap();
        // The profile's own folder with content must stay as it is.
        fs::create_dir_all(profile.join("Music")).unwrap();
        fs::write(profile.join("Music").join("own.txt"), b"own").unwrap();

        prepare(&profile, &home).unwrap();
        assert_eq!(fs::read(profile.join("Documents").join("keep.txt")).unwrap(), b"precious");
        assert!(!is_link(&profile.join("Music")));
        assert_eq!(fs::read(profile.join("Music").join("own.txt")).unwrap(), b"own");
        remove(&root, "p1").unwrap();
        assert!(home.join("Documents").join("keep.txt").exists());
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn users_own_links_are_followed_but_not_windows_legacy_ones() {
        let base = temp("own-links");
        let (home, root) = fake_home(&base);
        let moved = base.join("other-drive").join("Projects");
        fs::create_dir_all(&moved).unwrap();
        fs::write(moved.join("code.rs"), b"code").unwrap();
        junction::create(&home.join("Projects"), &moved).unwrap();
        junction::create(&home.join("My Documents"), &home.join("Documents")).unwrap();
        let attrib = std::process::Command::new(win::windows_program("System32\\attrib.exe"))
            .args(["+H", "+S", "/L"])
            .arg(home.join("My Documents"))
            .status();
        assert!(attrib.unwrap().success());

        let profile = dir(&root, "p1").unwrap();
        prepare(&profile, &home).unwrap();
        assert_eq!(fs::read(profile.join("Projects").join("code.rs")).unwrap(), b"code");
        assert!(fs::symlink_metadata(profile.join("My Documents")).is_err());

        // The other drive is unplugged: the link in the home still counts.
        fs::rename(base.join("other-drive"), base.join("unplugged")).unwrap();
        prepare(&profile, &home).unwrap();
        assert!(is_link(&profile.join("Projects")));
        fs::rename(base.join("unplugged"), base.join("other-drive")).unwrap();

        remove(&root, "p1").unwrap();
        assert!(is_link(&home.join("Projects")));
        assert_eq!(fs::read(moved.join("code.rs")).unwrap(), b"code");
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn profiles_folder_is_not_linked_when_spelled_differently() {
        let base = temp("spelling");
        let (home, _) = fake_home(&base);
        let root = PathBuf::from(home.join(".isolate").join("profiles").to_string_lossy().to_uppercase());
        prepare(&root.join("p"), &home).unwrap();
        assert!(fs::symlink_metadata(root.join("p").join(".isolate")).is_err(), "profile contains itself");
        remove(&root, "p").unwrap();
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn long_paths_and_odd_names_are_linked() {
        use std::os::windows::ffi::OsStringExt;
        let base = temp("long");
        let (home, root) = fake_home(&base);
        let root = root.join("r".repeat(100));
        let not_unicode = std::ffi::OsString::from_wide(&[0x61, 0xD800, 0x62]);
        let names = ["L".repeat(200).into(), " % & ^ '日本 é".into(), not_unicode];
        for name in &names {
            fs::create_dir_all(home.join(name)).unwrap();
        }
        let profile = dir(&root, "p1").unwrap();
        prepare(&profile, &home).unwrap();
        for name in &names {
            assert!(is_link(&profile.join(name)) && profile.join(name).is_dir(), "{name:?}");
        }
        remove(&root, "p1").unwrap();
        for name in &names {
            assert!(home.join(name).is_dir(), "{name:?}");
        }
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn profile_in_use_stays_complete_and_can_be_deleted_later() {
        let base = temp("in-use");
        let (home, root) = fake_home(&base);
        let profile = dir(&root, "p1").unwrap();
        prepare(&profile, &home).unwrap();
        let logins: Vec<PathBuf> = (0..20).map(|i| profile.join("AppData").join("Roaming").join(format!("App{i:02}"))).collect();
        for login in &logins {
            fs::write(login, b"login").unwrap();
        }
        // Share modes: reading only, and everything including delete.
        for share in [1, 7] {
            let open = fs::OpenOptions::new().read(true).share_mode(share).open(&logins[10]).unwrap();
            assert!(remove(&root, "p1").unwrap_err().contains("still running"));
            drop(open);
            assert!(logins.iter().all(|l| l.exists()), "logins lost");
            assert!(is_link(&profile.join("Documents")), "links lost");
        }
        remove(&root, "p1").unwrap();
        assert_eq!(fs::read_dir(&root).unwrap().count(), 0);
        assert!(remove(&root, "p1").unwrap_err().contains("does not exist"));
        assert!(remove_link(&profile).is_ok(), "a link that is already gone");
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn interrupted_delete_is_finished_by_the_next_one() {
        let base = temp("leftover");
        let (home, root) = fake_home(&base);
        let profile = dir(&root, "p1").unwrap();
        prepare(&profile, &home).unwrap();
        fs::rename(&profile, root.join(".deleting-p1")).unwrap();
        assert!(list(&root).is_empty());
        remove(&root, "p1").unwrap();
        assert_eq!(fs::read_dir(&root).unwrap().count(), 0);

        // Same, with a new profile of that name; and a leftover that is a link.
        prepare(&profile, &home).unwrap();
        junction::create(&root.join(".deleting-p1"), &home).unwrap();
        remove(&root, "p1").unwrap();
        assert_eq!(fs::read_dir(&root).unwrap().count(), 0);
        assert!(home.join("Documents").join("keep.txt").exists());
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn read_only_files_and_links_are_deleted() {
        let base = temp("read-only");
        let (home, root) = fake_home(&base);
        let profile = dir(&root, "p1").unwrap();
        prepare(&profile, &home).unwrap();
        let folder = profile.join("AppData").join("Roaming").join("App");
        fs::create_dir_all(&folder).unwrap();
        fs::write(folder.join("file"), b"x").unwrap();
        junction::create(&folder.join("link"), &home.join("Documents")).unwrap();
        // Symbolic links need developer mode or admin rights: only tested if possible.
        let keep = home.join("Documents").join("keep.txt");
        let _ = std::os::windows::fs::symlink_file(&keep, folder.join("file-link"));
        let _ = std::os::windows::fs::symlink_dir(home.join("Documents"), folder.join("dir-link"));
        for path in [folder.join("link"), folder.join("file"), folder.clone(), keep.clone(), home.join("Documents")] {
            let mut permissions = fs::symlink_metadata(&path).unwrap().permissions();
            permissions.set_readonly(true);
            fs::set_permissions(&path, permissions).unwrap();
        }
        remove(&root, "p1").unwrap();
        assert!(!profile.exists());
        assert_eq!(fs::read(&keep).unwrap(), b"precious");
        assert!(fs::metadata(&keep).unwrap().permissions().readonly(), "the real file was changed");
        assert!(fs::metadata(home.join("Documents")).unwrap().permissions().readonly(), "the real folder was changed");
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn very_deep_folders_are_deleted() {
        let base = temp("deep");
        let (home, root) = fake_home(&base);
        let profile = dir(&root, "p1").unwrap();
        prepare(&profile, &home).unwrap();
        let mut path = std::path::absolute(profile.join("AppData")).unwrap();
        for _ in 0..1000 {
            path.push("d");
            fs::create_dir(&path).unwrap();
        }
        // A small stack stands for a much deeper folder.
        let small_stack = std::thread::Builder::new().stack_size(256 * 1024);
        small_stack.spawn(move || remove(&root, "p1").unwrap()).unwrap().join().unwrap();
        assert!(!profile.exists());
        fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn folders_cannot_be_swapped_for_links_while_their_links_are_removed() {
        let base = temp("swap");
        let (home, _) = fake_home(&base);
        let folder = base.join("tree").join("App");
        fs::create_dir_all(&folder).unwrap();
        // While the delete walks a folder, neither it nor its parent can go away ...
        let open = open_real_folder(&folder).unwrap();
        assert!(fs::remove_dir(&folder).is_err());
        assert!(fs::rename(&folder, base.join("tree").join("moved")).is_err());
        assert!(fs::rename(base.join("tree"), base.join("moved")).is_err());
        drop(open);
        // ... and a link that was put there before is not entered.
        fs::remove_dir(&folder).unwrap();
        junction::create(&folder, &home).unwrap();
        assert!(open_real_folder(&folder).is_err());
        remove_links(&base.join("tree")).unwrap();
        assert!(fs::symlink_metadata(&folder).is_err());
        assert!(home.join("Documents").join("keep.txt").exists());
        fs::remove_dir_all(&base).unwrap();
    }
}
