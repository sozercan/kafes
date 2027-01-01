//! Puts files on the clipboard, as File Explorer does when the user copies them.

use std::os::windows::ffi::OsStrExt as _;
use std::path::Path;
use std::thread::sleep;
use std::time::Duration;

use windows::Win32::Foundation::HANDLE;
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData,
};
use windows::Win32::System::Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock};
use windows::Win32::System::Ole::CF_HDROP;
use windows::Win32::UI::Shell::DROPFILES;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, HWND_MESSAGE, WINDOW_EX_STYLE, WINDOW_STYLE,
};
use windows::core::{Error, Owned, w};

use crate::Result;

/// `request` has one path in each line.
pub fn copy(request: &str) -> Result<()> {
    let request = crate::patiently(|| std::fs::read_to_string(request))?;
    // Each path ends with a null, and the list with another.
    let mut paths: Vec<u16> = Vec::new();
    for path in request.lines().filter(|path| !path.is_empty()) {
        paths.extend(Path::new(path).as_os_str().encode_wide().chain([0]));
    }
    if paths.is_empty() {
        return Err("There are no files.".into());
    }
    paths.push(0);

    let header = DROPFILES {
        pFiles: size_of::<DROPFILES>() as u32,
        fWide: true.into(),
        ..DROPFILES::default()
    };
    // SAFETY: The memory has room for the header and the paths. Windows owns it once it is on the
    // clipboard. The window lives until this program ends.
    unsafe {
        let memory = Owned::new(GlobalAlloc(
            GMEM_MOVEABLE,
            size_of::<DROPFILES>() + size_of_val(&paths[..]),
        )?);
        let target = GlobalLock(*memory).cast::<u8>();
        if target.is_null() {
            return Err(Error::from_thread().into());
        }
        target.cast::<DROPFILES>().write_unaligned(header);
        std::ptr::copy_nonoverlapping(
            paths.as_ptr().cast::<u8>(),
            target.add(size_of::<DROPFILES>()),
            size_of_val(&paths[..]),
        );
        let _ = GlobalUnlock(*memory);

        // The clipboard takes nothing from a program without a window.
        let window = CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            w!("STATIC"),
            None,
            WINDOW_STYLE::default(),
            0,
            0,
            0,
            0,
            Some(HWND_MESSAGE),
            None,
            None,
            None,
        )?;
        // Another program can have it open for a moment.
        let mut attempts = 0;
        while let Err(error) = OpenClipboard(Some(window)) {
            attempts += 1;
            if attempts == 20 {
                return Err(error.into());
            }
            sleep(Duration::from_millis(50));
        }
        let result = EmptyClipboard()
            .and_then(|()| SetClipboardData(u32::from(CF_HDROP.0), Some(HANDLE(memory.0))))
            .map(|_| std::mem::forget(memory));
        let _ = CloseClipboard();
        Ok(result?)
    }
}
