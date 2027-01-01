//! Thin wrappers around the Windows APIs the launcher needs: elevation,
//! the real home and Desktop folders, icons and message boxes. Shortcuts live in `shortcut.rs`,
//! junctions in `junction.rs`.

use std::ffi::c_void;
use std::path::{Path, PathBuf};

use windows::core::{HSTRING, PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, HANDLE, SIZE};
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleDC, DeleteDC, DeleteObject, GetDIBits, GetObjectW, BITMAP, BITMAPINFO,
    BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS, HBITMAP, HGDIOBJ,
};
use windows::Win32::Security::{GetTokenInformation, TokenElevation, TOKEN_ELEVATION, TOKEN_QUERY};
use windows::Win32::System::Com::{
    CoInitializeEx, CoTaskMemFree, COINIT_APARTMENTTHREADED,
};
use windows::Win32::System::SystemInformation::GetSystemWindowsDirectoryW;
use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
use windows::Win32::UI::Shell::{
    GetUserProfileDirectoryW, IShellItemImageFactory,
    SHCreateItemFromParsingName, SHGetKnownFolderPath, ShellExecuteExW, FOLDERID_Desktop,
    KF_FLAG_DEFAULT, SHELLEXECUTEINFOW, SIIGBF_BIGGERSIZEOK, SIIGBF_ICONONLY,
};
use windows::Win32::UI::WindowsAndMessaging::{
    MessageBoxW, MB_ICONERROR, MB_OK,
    SW_SHOWNORMAL,
};

/// Initializes COM for the current thread (safe to call more than once).
pub fn com_init() {
    unsafe {
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
    }
}

/// True if this process already runs as administrator.
pub fn is_elevated() -> bool {
    unsafe {
        let mut token = HANDLE::default();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token).is_err() {
            return false;
        }
        let mut elevation = TOKEN_ELEVATION::default();
        let mut len = 0u32;
        let ok = GetTokenInformation(
            token,
            TokenElevation,
            Some(&mut elevation as *mut _ as *mut c_void),
            size_of::<TOKEN_ELEVATION>() as u32,
            &mut len,
        )
        .is_ok();
        let _ = CloseHandle(token);
        ok && elevation.TokenIsElevated != 0
    }
}

/// Starts `exe` with the UAC prompt ("Run as administrator").
pub fn run_as_admin(exe: &Path, params: &str, cwd: Option<&Path>) -> Result<(), String> {
    let file = HSTRING::from(exe.as_os_str());
    let params = HSTRING::from(params);
    let dir = cwd.map(|d| HSTRING::from(d.as_os_str()));
    let verb = HSTRING::from("runas");
    let mut info = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
        lpVerb: PCWSTR(verb.as_ptr()),
        lpFile: PCWSTR(file.as_ptr()),
        lpParameters: PCWSTR(params.as_ptr()),
        lpDirectory: dir.as_ref().map_or(PCWSTR::null(), |d| PCWSTR(d.as_ptr())),
        nShow: SW_SHOWNORMAL.0,
        ..Default::default()
    };
    unsafe { ShellExecuteExW(&mut info) }.map_err(|e| {
        // 0x800704C7 = ERROR_CANCELLED: the user clicked "No" in the UAC prompt.
        if e.code().0 as u32 == 0x8007_04C7 {
            "administrator start was cancelled".to_string()
        } else {
            format!("cannot start as administrator: {}", e.message())
        }
    })
}

/// The user's real home folder (e.g. `C:\Users\user`) as Windows records it
/// for this account. Unlike `%USERPROFILE%`, a profile can't redirect it.
pub fn real_home_dir() -> Option<PathBuf> {
    unsafe {
        let mut token = HANDLE::default();
        OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token).ok()?;
        let mut buf = [0u16; 1024];
        let mut len = buf.len() as u32;
        let found = GetUserProfileDirectoryW(token, Some(PWSTR(buf.as_mut_ptr())), &mut len).is_ok();
        let _ = CloseHandle(token);
        found.then(|| PathBuf::from(from_wide(&buf))).filter(|p| p.is_dir())
    }
}

/// The user's Desktop folder (follows OneDrive or other redirection).
pub fn desktop_dir() -> Result<PathBuf, String> {
    unsafe {
        let path = SHGetKnownFolderPath(&FOLDERID_Desktop, KF_FLAG_DEFAULT, None)
            .map_err(|e| format!("cannot find the Desktop folder: {}", e.message()))?;
        let text = path.to_string();
        CoTaskMemFree(Some(path.0 as *const c_void));
        text.map(PathBuf::from).map_err(|e| format!("cannot read the Desktop path: {e}"))
    }
}

/// Shows an error in a Windows message box: for errors that would otherwise
/// go unseen (no console window, or the launcher window failed to open).
pub fn show_error(title: &str, text: &str) {
    unsafe {
        MessageBoxW(None, &HSTRING::from(text), &HSTRING::from(title), MB_OK | MB_ICONERROR);
    }
}

/// Full path of a program in the Windows folder (e.g. `C:\Windows\explorer.exe`).
/// Programs are never looked up by bare name: Windows would first search the
/// folder isolate.exe sits in (e.g. Downloads), where a fake could be planted.
pub fn windows_program(relative: &str) -> PathBuf {
    let mut buf = [0u16; 512];
    let len = unsafe { GetSystemWindowsDirectoryW(Some(&mut buf)) } as usize;
    let windows = if len > 0 && len < buf.len() {
        PathBuf::from(from_wide(&buf))
    } else {
        std::env::var_os("SystemRoot").map_or_else(|| PathBuf::from("C:\\Windows"), PathBuf::from)
    };
    windows.join(relative)
}

/// Text from a NUL-terminated UTF-16 buffer filled in by a Windows API.
pub fn from_wide(buf: &[u16]) -> String {
    let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    String::from_utf16_lossy(&buf[..end])
}

/// Icon of a file, shortcut or `shell:AppsFolder\<AppID>` as RGBA
/// (premultiplied alpha), exactly as Explorer / the Start menu shows it.
pub fn icon_rgba(source: &str, size: i32) -> Option<(usize, usize, Vec<u8>)> {
    unsafe {
        let factory: IShellItemImageFactory =
            SHCreateItemFromParsingName(&HSTRING::from(source), None).ok()?;
        let bitmap = factory
            .GetImage(SIZE { cx: size, cy: size }, SIIGBF_ICONONLY | SIIGBF_BIGGERSIZEOK)
            .ok()?;
        let result = bitmap_rgba(bitmap);
        let _ = DeleteObject(HGDIOBJ(bitmap.0));
        result
    }
}

/// Copies a Windows bitmap into RGBA bytes (width, height, pixels); icons
/// without an alpha channel become fully opaque.
unsafe fn bitmap_rgba(bitmap: HBITMAP) -> Option<(usize, usize, Vec<u8>)> {
    let mut bm = BITMAP::default();
    let got = unsafe {
        GetObjectW(
            HGDIOBJ(bitmap.0),
            size_of::<BITMAP>() as i32,
            Some(&mut bm as *mut _ as *mut c_void),
        )
    };
    if got == 0 || bm.bmWidth <= 0 || bm.bmHeight == 0 {
        return None;
    }
    let (w, h) = (bm.bmWidth, bm.bmHeight.abs());
    let mut info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: w,
            biHeight: -h, // top-down rows
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut pixels = vec![0u8; (w * h * 4) as usize];
    let rows = unsafe {
        let dc = CreateCompatibleDC(None);
        let rows = GetDIBits(
            dc,
            bitmap,
            0,
            h as u32,
            Some(pixels.as_mut_ptr() as *mut c_void),
            &mut info,
            DIB_RGB_COLORS,
        );
        let _ = DeleteDC(dc);
        rows
    };
    if rows == 0 {
        return None;
    }
    let has_alpha = pixels.chunks_exact(4).any(|p| p[3] != 0);
    for p in pixels.chunks_exact_mut(4) {
        p.swap(0, 2); // BGRA -> RGBA
        if !has_alpha {
            p[3] = 255;
        }
    }
    Some((w as usize, h as usize, pixels))
}

