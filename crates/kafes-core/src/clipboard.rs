//! Keep the native Mac clipboard, restricting negotiation and requests in text mode.
use ironrdp::client::rdp::RdpInputSender;
use ironrdp::cliprdr::backend::{
    ClipboardMessage, ClipboardMessageProxy, CliprdrBackend, CliprdrBackendFactory,
};
use ironrdp::cliprdr::pdu::{
    ClipboardFormat, ClipboardFormatId, ClipboardGeneralCapabilityFlags, FileContentsRequest,
    FileContentsResponse, FormatDataRequest, FormatDataResponse, LockDataId,
};
use ironrdp::core::IntoOwned;
use ironrdp_cliprdr_native::MacClipboard;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClipboardMode {
    Off,
    Text,
    Full,
}

const TEXT: ClipboardFormatId = ClipboardFormatId::CF_UNICODETEXT;

pub(crate) fn open(
    mode: ClipboardMode,
    sender: RdpInputSender,
) -> Option<(MacClipboard, Box<dyn CliprdrBackendFactory + Send>)> {
    if mode == ClipboardMode::Off {
        return None;
    }
    let native = MacClipboard::new(Proxy {
        mode,
        sender: sender.clone(),
    })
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

fn text_formats(formats: &[ClipboardFormat]) -> Vec<ClipboardFormat> {
    if formats
        .iter()
        .any(|format| format.id == TEXT && format.name.is_none())
    {
        vec![ClipboardFormat::new(TEXT)]
    } else {
        Vec::new()
    }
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
        if request.format == TEXT {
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
        assert!(text_only(SendInitiatePaste(bitmap)).is_none());
        assert!(matches!(
            text_only(SendInitiatePaste(TEXT)),
            Some(SendInitiatePaste(TEXT))
        ));
        assert!(
            matches!(text_only(SendInitiateFileCopy(vec![])), Some(SendInitiateCopy(v)) if v.is_empty())
        );
    }
}
