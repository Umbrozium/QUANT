//! Directory junctions made with the Windows API directly instead of
//! `cmd /C mklink /J`: no extra process per link (a new profile gets ~80),
//! and safe for every folder name (cmd expands `%NAME%` even inside quotes).
//! Junctions need no administrator rights, unlike symbolic links.

use std::ffi::{c_void, OsStr, OsString};
use std::fs::{self, File, OpenOptions};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::AsRawHandle;
use std::path::Path;
use std::time::Duration;

use windows::Win32::Foundation::{ERROR_SHARING_VIOLATION, HANDLE};
use windows::Win32::Storage::FileSystem::{FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT};
use windows::Win32::System::IO::DeviceIoControl;

/// Control code that writes a reparse point (winioctl.h).
const FSCTL_SET_REPARSE_POINT: u32 = 0x0009_00A4;
/// Reparse tag of a junction ("mount point").
const IO_REPARSE_TAG_MOUNT_POINT: u32 = 0xA000_0003;

/// Creates the new folder `link` as a junction to the existing folder `target`.
/// On failure nothing is left behind.
pub fn create(link: &Path, target: &Path) -> Result<(), String> {
    let fail = |why: String| format!("cannot link {} -> {}: {why}", link.display(), target.display());
    let target_text = local_absolute(target).map_err(fail)?;
    let buffer = mount_point_buffer(&target_text).map_err(fail)?;
    fs::create_dir(link).map_err(|e| fail(e.to_string()))?;
    if let Err(why) = write_reparse_point(link, &buffer) {
        let _ = fs::remove_dir(link); // remove the empty folder we just made
        return Err(fail(why));
    }
    Ok(())
}

/// Turns the existing empty folder `link` into a junction to `target`. Fails
/// without changing anything when the folder has content.
pub fn convert_empty_folder(link: &Path, target: &Path) -> Result<(), String> {
    let buffer = mount_point_buffer(&local_absolute(target)?)?;
    write_reparse_point(link, &buffer)
}

/// Absolute path of `target` as plain text (`C:\…`, no `\\?\` prefix).
/// Junctions can only point to folders on local drives, not network shares.
fn local_absolute(target: &Path) -> Result<OsString, String> {
    let absolute = std::path::absolute(target).map_err(|e| e.to_string())?;
    // As UTF-16, not as text: Windows allows names that are not valid Unicode.
    let wide: Vec<u16> = absolute.as_os_str().encode_wide().collect();
    let verbatim: Vec<u16> = r"\\?\".encode_utf16().collect();
    let mut path = wide.strip_prefix(verbatim.as_slice()).unwrap_or(&wide);
    let is_letter = |c: u16| u8::try_from(c).is_ok_and(|b| b.is_ascii_alphabetic());
    let is_drive_path = path.len() >= 3 && is_letter(path[0]) && path[1..3] == [u16::from(b':'), u16::from(b'\\')];
    if !is_drive_path {
        return Err("a junction can only point to a folder on a local drive".into());
    }
    // `C:\` keeps its backslash, `C:\dir\` loses the trailing one.
    while path.len() > 3 && path.last() == Some(&u16::from(b'\\')) {
        path = &path[..path.len() - 1];
    }
    Ok(OsString::from_wide(path))
}

/// REPARSE_DATA_BUFFER for a junction to `target` (e.g. `C:\Users\user\Music`):
/// header, then "\??\" + target and target again as the display name.
fn mount_point_buffer(target: impl AsRef<OsStr>) -> Result<Vec<u8>, String> {
    let print: Vec<u16> = target.as_ref().encode_wide().collect();
    let substitute: Vec<u16> = r"\??\".encode_utf16().chain(print.iter().copied()).collect();
    let substitute_bytes = substitute.len() * 2;
    let print_bytes = print.len() * 2;
    // Four u16 offset/length fields + both names with their NUL terminators.
    let data_len = 8 + substitute_bytes + 2 + print_bytes + 2;
    let too_long = || "path is too long for a junction".to_string();
    let data_len = u16::try_from(data_len).map_err(|_| too_long())?;

    let mut buffer = Vec::with_capacity(8 + usize::from(data_len));
    buffer.extend(IO_REPARSE_TAG_MOUNT_POINT.to_le_bytes());
    buffer.extend(data_len.to_le_bytes());
    buffer.extend(0u16.to_le_bytes()); // reserved
    buffer.extend(0u16.to_le_bytes()); // substitute name offset
    buffer.extend((substitute_bytes as u16).to_le_bytes());
    buffer.extend(((substitute_bytes + 2) as u16).to_le_bytes()); // print name offset
    buffer.extend((print_bytes as u16).to_le_bytes());
    for unit in substitute.iter().chain(&[0]).chain(&print).chain(&[0]) {
        buffer.extend(unit.to_le_bytes());
    }
    Ok(buffer)
}

/// Writes the reparse data into the (empty) folder `link`.
fn write_reparse_point(link: &Path, buffer: &[u8]) -> Result<(), String> {
    let folder = open_exclusive(link).map_err(|e| e.to_string())?;
    let mut returned = 0u32;
    unsafe {
        DeviceIoControl(
            HANDLE(folder.as_raw_handle()),
            FSCTL_SET_REPARSE_POINT,
            Some(buffer.as_ptr() as *const c_void),
            buffer.len() as u32,
            None,
            0,
            Some(&mut returned),
            None,
        )
    }
    .map_err(|e| e.message().to_string())
}

/// Opens the folder `link` itself (not what it may point to) for writing.
/// Waits up to ~2 s while another launch or a virus scanner has it open.
fn open_exclusive(link: &Path) -> std::io::Result<File> {
    let mut options = OpenOptions::new(); // unlike CreateFileW: also handles paths over 260 characters
    options
        .write(true)
        .share_mode(0)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS.0 | FILE_FLAG_OPEN_REPARSE_POINT.0);
    for _ in 0..100 {
        match options.open(link) {
            Err(e) if e.raw_os_error() == Some(ERROR_SHARING_VIOLATION.0 as i32) => {
                std::thread::sleep(Duration::from_millis(20));
            }
            result => return result,
        }
    }
    options.open(link)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn buffer_layout_matches_windows_format() {
        let buffer = mount_point_buffer(r"C:\x").unwrap();
        let u16_at = |i: usize| u16::from_le_bytes([buffer[i], buffer[i + 1]]);
        // "\??\C:\x" = 8 chars = 16 bytes, "C:\x" = 4 chars = 8 bytes
        assert_eq!(u32::from_le_bytes(buffer[0..4].try_into().unwrap()), IO_REPARSE_TAG_MOUNT_POINT);
        assert_eq!(u16_at(4) as usize, 8 + 16 + 2 + 8 + 2); // data length
        assert_eq!((u16_at(8), u16_at(10), u16_at(12), u16_at(14)), (0, 16, 18, 8));
        assert_eq!(buffer.len(), 8 + u16_at(4) as usize);
    }

    #[test]
    fn target_paths_are_cleaned_and_checked() {
        assert_eq!(local_absolute(Path::new(r"C:\a\b\")).unwrap(), r"C:\a\b");
        assert_eq!(local_absolute(Path::new(r"\\?\C:\a")).unwrap(), r"C:\a");
        assert_eq!(local_absolute(Path::new(r"C:\")).unwrap(), r"C:\");
        assert!(local_absolute(Path::new(r"\\server\share\dir")).is_err());
    }

    #[test]
    fn links_folder_with_percent_signs_and_cleans_up_on_error() {
        let base = std::env::temp_dir().join(format!("isolate-junction-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let target = base.join("100%PATH% done & more");
        fs::create_dir_all(&target).unwrap();
        fs::write(target.join("f.txt"), b"ok").unwrap();

        let link = base.join("link");
        create(&link, &target).unwrap();
        assert_eq!(fs::read(link.join("f.txt")).unwrap(), b"ok");
        assert!(fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
        // A second junction with the same name fails and leaves the first one intact.
        assert!(create(&link, &target).is_err());
        assert_eq!(fs::read(link.join("f.txt")).unwrap(), b"ok");

        fs::remove_dir(&link).unwrap(); // removes the link only
        assert!(target.join("f.txt").exists());
        fs::remove_dir_all(&base).unwrap();
    }
}
