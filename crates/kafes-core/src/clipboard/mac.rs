//! Keep the native Mac clipboard, restricting negotiation and requests in text mode.
use ironrdp::client::rdp::RdpInputSender;
use ironrdp::cliprdr::backend::{
    ClipboardMessage, ClipboardMessageProxy, CliprdrBackend, CliprdrBackendFactory,
};
use ironrdp::cliprdr::pdu::{
    ClipboardFormat, ClipboardFormatId, ClipboardFormatName, ClipboardGeneralCapabilityFlags,
    FileContentsRequest, FileContentsResponse, FormatDataRequest, FormatDataResponse, LockDataId,
};
use ironrdp::core::IntoOwned;
pub(crate) use ironrdp_cliprdr_native::MacClipboard as NativeClipboard;

use super::{ClipboardMode, ClipboardWaker};

const TEXT: ClipboardFormatId = ClipboardFormatId::CF_UNICODETEXT;

pub(crate) fn open(
    mode: ClipboardMode,
    sender: RdpInputSender,
    waker: ClipboardWaker,
) -> Option<(NativeClipboard, Box<dyn CliprdrBackendFactory + Send>)> {
    if mode == ClipboardMode::Off {
        return None;
    }
    let proxy = Proxy {
        mode,
        sender: sender.clone(),
    };
    let native = NativeClipboard::with_waker(proxy, move || waker.wake())
        .inspect_err(|error| tracing::warn!(%error, "Clipboard unavailable"))
        .ok()?;
    let factory = native.backend_factory();
    let factory: Box<dyn CliprdrBackendFactory + Send> = if mode == ClipboardMode::Text {
        Box::new(TextFactory { factory, sender })
    } else {
        factory
    };
    Some((native, factory))
}

#[derive(Debug)]
struct Proxy {
    mode: ClipboardMode,
    sender: RdpInputSender,
}

fn text_only(message: ClipboardMessage) -> Option<ClipboardMessage> {
    use ClipboardMessage::*;
    match message {
        SendInitiateCopy(formats) => Some(SendInitiateCopy(text_formats(&formats))),
        SendInitiatePaste(TEXT) | SendFormatData(_) | Error(_) => Some(message),
        SendInitiateFileCopy(_) => Some(SendInitiateCopy(Vec::new())),
        _ => None,
    }
}

/// Text, and the format that keeps a password out of the clipboard history of Windows.
fn text_formats(formats: &[ClipboardFormat]) -> Vec<ClipboardFormat> {
    let text = |format: &ClipboardFormat| format.id == TEXT && format.name.is_none();
    if !formats.iter().any(text) {
        return Vec::new();
    }
    let excluded = Some(ClipboardFormatName::EXCLUDE_FROM_MONITORS);
    let mut formats = formats.to_vec();
    formats.retain(|format| text(format) || format.name == excluded);
    formats
}

impl ClipboardMessageProxy for Proxy {
    fn send_clipboard_message(&self, message: ClipboardMessage) {
        let message = if self.mode == ClipboardMode::Text {
            text_only(message)
        } else {
            Some(message)
        };
        if let Some(message) = message {
            let _ = self.sender.send_clipboard(message);
        }
    }
}

struct TextFactory {
    factory: Box<dyn CliprdrBackendFactory + Send>,
    sender: RdpInputSender,
}

impl CliprdrBackendFactory for TextFactory {
    fn build_cliprdr_backend(&self) -> Box<dyn CliprdrBackend> {
        Box::new(TextBackend {
            native: self.factory.build_cliprdr_backend(),
            sender: self.sender.clone(),
        })
    }
}

#[derive(Debug)]
struct TextBackend {
    native: Box<dyn CliprdrBackend>,
    sender: RdpInputSender,
}

ironrdp::core::impl_as_any!(TextBackend);

impl CliprdrBackend for TextBackend {
    fn temporary_directory(&self) -> &str {
        self.native.temporary_directory()
    }
    fn client_capabilities(&self) -> ClipboardGeneralCapabilityFlags {
        ClipboardGeneralCapabilityFlags::empty()
    }
    fn on_process_negotiated_capabilities(&mut self, _: ClipboardGeneralCapabilityFlags) {
        self.native
            .on_process_negotiated_capabilities(ClipboardGeneralCapabilityFlags::empty());
    }
    fn on_ready(&mut self) {
        self.native.on_ready();
    }
    fn on_request_format_list(&mut self) {
        self.native.on_request_format_list();
    }
    fn on_remote_copy(&mut self, offered: &[ClipboardFormat]) {
        let formats = text_formats(offered);
        // Passing a filtered, empty list to the native backend erases the Mac pasteboard.
        if !formats.is_empty() {
            self.native.on_remote_copy(&formats);
        }
    }
    fn on_format_data_request(&mut self, request: FormatDataRequest) {
        // Mac images, which the native backend would send as well, have standard formats.
        if request.format == TEXT || request.format.is_registered() {
            self.native.on_format_data_request(request);
        } else {
            let _ = self.sender.send_clipboard(ClipboardMessage::SendFormatData(
                FormatDataResponse::new_error().into_owned(),
            ));
        }
    }
    fn on_format_data_response(&mut self, response: FormatDataResponse<'_>) {
        self.native.on_format_data_response(response);
    }
    fn on_file_contents_request(&mut self, _: FileContentsRequest) {}
    fn on_file_contents_response(&mut self, _: FileContentsResponse<'_>) {}
    fn on_lock(&mut self, _: LockDataId) {}
    fn on_unlock(&mut self, _: LockDataId) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use ClipboardMessage::*;

    #[test]
    fn only_unicode_text_crosses_in_text_mode() {
        let bitmap = ClipboardFormatId::CF_DIB;
        let offered = [ClipboardFormat::new(bitmap), ClipboardFormat::new(TEXT)];
        assert_eq!(text_formats(&offered), [ClipboardFormat::new(TEXT)]);
        assert!(
            matches!(text_only(SendInitiateCopy(offered.to_vec())), Some(SendInitiateCopy(v)) if v == [ClipboardFormat::new(TEXT)])
        );
        let excluded = ClipboardFormat::new(ClipboardFormatId::new(0xC0FC))
            .with_name(ClipboardFormatName::EXCLUDE_FROM_MONITORS);
        let password = [ClipboardFormat::new(TEXT), excluded.clone()];
        assert_eq!(text_formats(&password), password);
        assert!(text_formats(&[ClipboardFormat::new(bitmap), excluded]).is_empty());
        assert!(text_only(SendInitiatePaste(bitmap)).is_none());
        assert!(matches!(
            text_only(SendInitiatePaste(TEXT)),
            Some(SendInitiatePaste(TEXT))
        ));
        assert!(
            matches!(text_only(SendInitiateFileCopy(vec![])), Some(SendInitiateCopy(v)) if v.is_empty())
        );
    }

    /// Tells which formats reach the native clipboard, and takes no files.
    #[derive(Debug)]
    struct Native(std::sync::mpsc::Sender<Vec<ClipboardFormatId>>);

    ironrdp::core::impl_as_any!(Native);

    impl CliprdrBackend for Native {
        fn temporary_directory(&self) -> &str {
            ""
        }
        fn client_capabilities(&self) -> ClipboardGeneralCapabilityFlags {
            ClipboardGeneralCapabilityFlags::all()
        }
        fn on_process_negotiated_capabilities(&mut self, flags: ClipboardGeneralCapabilityFlags) {
            assert!(flags.is_empty());
        }
        fn on_ready(&mut self) {}
        fn on_request_format_list(&mut self) {}
        fn on_remote_copy(&mut self, formats: &[ClipboardFormat]) {
            let ids = formats.iter().map(|format| format.id).collect();
            self.0.send(ids).unwrap();
        }
        fn on_format_data_request(&mut self, request: FormatDataRequest) {
            self.0.send(vec![request.format]).unwrap();
        }
        fn on_format_data_response(&mut self, _: FormatDataResponse<'_>) {}
        fn on_file_contents_request(&mut self, _: FileContentsRequest) {
            panic!("text mode has no files");
        }
        fn on_file_contents_response(&mut self, _: FileContentsResponse<'_>) {
            panic!("text mode has no files");
        }
        fn on_lock(&mut self, _: LockDataId) {}
        fn on_unlock(&mut self, _: LockDataId) {}
    }

    #[test]
    fn text_mode_keeps_images_and_files_from_the_native_clipboard() {
        let (reached, formats) = std::sync::mpsc::channel();
        let (sender, _queue) = RdpInputSender::channel(1);
        let mut backend = TextBackend {
            native: Box::new(Native(reached)),
            sender,
        };
        assert!(backend.client_capabilities().is_empty());
        backend.on_process_negotiated_capabilities(ClipboardGeneralCapabilityFlags::all());

        let images = [ClipboardFormatId::CF_DIB, ClipboardFormatId::CF_DIBV5];
        // An empty list would erase the Mac pasteboard.
        backend.on_remote_copy(&images.map(ClipboardFormat::new));
        assert!(formats.try_recv().is_err());
        backend.on_remote_copy(&[
            ClipboardFormat::new(ClipboardFormatId::CF_DIB),
            ClipboardFormat::new(TEXT),
        ]);
        assert_eq!(formats.try_recv().unwrap(), [TEXT]);

        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        assert_eq!(formats.try_recv().unwrap(), [TEXT]);
        // Windows can ask for what was never offered.
        for format in images {
            backend.on_format_data_request(FormatDataRequest { format });
            assert!(formats.try_recv().is_err());
        }
    }
}
