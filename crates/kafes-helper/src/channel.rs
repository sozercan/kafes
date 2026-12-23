//! The dynamic virtual channel to Kafes on the Mac.

use std::sync::mpsc::{Receiver, channel};

use kafes_helper::protocol::CHANNEL;
use windows::Win32::Foundation::{CloseHandle, ERROR_INVALID_DATA, ERROR_IO_PENDING, HANDLE};
use windows::Win32::Storage::FileSystem::{ReadFile, WriteFile};
use windows::Win32::System::IO::{GetOverlappedResult, OVERLAPPED};
use windows::Win32::System::RemoteDesktop::{
    CHANNEL_CHUNK_LENGTH, CHANNEL_PDU_HEADER, WTS_CHANNEL_OPTION_DYNAMIC, WTS_CURRENT_SESSION,
    WTSFreeMemory, WTSVirtualChannelOpenEx, WTSVirtualChannelQuery, WTSVirtualFileHandle,
};
use windows::Win32::System::Threading::CreateEventW;
use windows::core::{Error, PCSTR, Result};

/// Windows closes the channel with the program.
#[derive(Clone, Copy)]
pub struct Channel {
    file: HANDLE,
}

// SAFETY: Any thread may read and write the file of a channel.
unsafe impl Send for Channel {}

impl Channel {
    /// Fails unless this session is connected to a Kafes that listens.
    pub fn open() -> Result<Self> {
        let name = std::ffi::CString::new(CHANNEL).expect("a name without NUL");
        let mut buffer = std::ptr::null_mut();
        let mut length = 0;
        // SAFETY: The name is NUL-terminated and the results are only used on success. The
        // buffer holds the handle, and is freed once.
        unsafe {
            let channel = WTSVirtualChannelOpenEx(
                WTS_CURRENT_SESSION,
                PCSTR(name.as_ptr().cast()),
                WTS_CHANNEL_OPTION_DYNAMIC,
            )?;
            WTSVirtualChannelQuery(channel, WTSVirtualFileHandle, &mut buffer, &mut length)?;
            let file = (length as usize >= size_of::<HANDLE>())
                .then(|| buffer.cast::<HANDLE>().read_unaligned());
            WTSFreeMemory(buffer);
            let file = file.ok_or_else(|| Error::from(ERROR_INVALID_DATA))?;
            Ok(Self { file })
        }
    }

    pub fn send(self, message: &[u8]) -> Result<()> {
        // SAFETY: `finish` waits, so the message and the operation outlive the write.
        let written = finish(self.file, |operation| unsafe {
            WriteFile(self.file, Some(message), None, Some(operation))
        })?;
        if written == message.len() {
            Ok(())
        } else {
            Err(ERROR_INVALID_DATA.into())
        }
    }

    /// Disconnects once the connection ends. Kafes has nothing to say on this channel.
    pub fn closed(self) -> Receiver<()> {
        let (sender, receiver) = channel();
        std::thread::spawn(move || {
            // The whole channel, not just its field, may move to this thread.
            let (channel, _sender) = (self, sender);
            while channel.discard().is_ok() {}
        });
        receiver
    }

    fn discard(self) -> Result<()> {
        let mut buffer = [0; size_of::<CHANNEL_PDU_HEADER>() + CHANNEL_CHUNK_LENGTH as usize];
        // SAFETY: `finish` waits, so the buffer and the operation outlive the read.
        finish(self.file, |operation| unsafe {
            ReadFile(self.file, Some(&mut buffer), None, Some(operation))
        })
        .map(drop)
    }
}

/// Starts an operation on the file, which Windows opened for overlapped ones only, and waits
/// for it. Returns how many bytes it moved.
fn finish(file: HANDLE, start: impl FnOnce(*mut OVERLAPPED) -> Result<()>) -> Result<usize> {
    // SAFETY: The event and the operation live until the wait is over.
    unsafe {
        let event = CreateEventW(None, true, false, None)?;
        let mut operation = OVERLAPPED {
            hEvent: event,
            ..OVERLAPPED::default()
        };
        let mut moved = 0;
        let result = match start(&mut operation) {
            Err(error) if error != ERROR_IO_PENDING.into() => Err(error),
            _ => GetOverlappedResult(file, &operation, &mut moved, true),
        };
        let _ = CloseHandle(event);
        result.map(|()| moved as usize)
    }
}
