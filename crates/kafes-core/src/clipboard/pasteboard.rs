//! A clipboard that the app reads and writes itself, for iOS. iOS asks the user before an app
//! may read what another one copied. So Windows only hears that there is something, and the app
//! reads it when a program in Windows pastes it.

use std::collections::VecDeque;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use ironrdp::client::rdp::RdpInputSender;
use ironrdp::cliprdr::backend::{ClipboardMessage, CliprdrBackend, CliprdrBackendFactory};
use ironrdp::cliprdr::pdu::{
    ClipboardFormat, ClipboardFormatId, ClipboardFormatName, ClipboardGeneralCapabilityFlags,
    FileContentsRequest, FileContentsResponse, FormatDataRequest, FormatDataResponse, LockDataId,
};
use ironrdp::core::IntoOwned as _;
use ironrdp_cliprdr_format::bitmap;

use super::{ClipboardMode, ClipboardWaker};

/// The most that crosses at once, in bytes.
const LIMIT: usize = 64 << 20;

/// Keeps the clipboard history of Windows from reading everything that is copied, which would
/// make iOS ask each time. It also keeps passwords out of there.
const EXCLUDE: ClipboardFormatId = ClipboardFormatId(0xC0FC);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Kind {
    /// UTF-8 for the app.
    Text,
    /// PNG for the app.
    Image,
}

impl Kind {
    fn of(format: ClipboardFormatId) -> Option<Self> {
        match format {
            ClipboardFormatId::CF_UNICODETEXT => Some(Self::Text),
            ClipboardFormatId::CF_DIB | ClipboardFormatId::CF_DIBV5 => Some(Self::Image),
            _ => None,
        }
    }

    fn encode(format: ClipboardFormatId, data: &[u8]) -> Option<Vec<u8>> {
        match format {
            ClipboardFormatId::CF_UNICODETEXT => Some(encode_text(std::str::from_utf8(data).ok()?)),
            ClipboardFormatId::CF_DIB => bitmap::png_to_cf_dib(data).ok(),
            ClipboardFormatId::CF_DIBV5 => bitmap::png_to_cf_dibv5(data).ok(),
            _ => None,
        }
    }

    fn decode(format: ClipboardFormatId, data: &[u8]) -> Option<Vec<u8>> {
        match format {
            ClipboardFormatId::CF_UNICODETEXT => decode_text(data).map(String::into_bytes),
            ClipboardFormatId::CF_DIB => bitmap::dib_to_png(data).ok(),
            ClipboardFormatId::CF_DIBV5 => bitmap::dibv5_to_png(data).ok(),
            _ => None,
        }
    }
}

fn encode_text(text: &str) -> Vec<u8> {
    let lines = text.replace("\r\n", "\n").replace('\r', "\n");
    let units = lines.replace('\n', "\r\n");
    units
        .encode_utf16()
        .chain([0])
        .flat_map(u16::to_le_bytes)
        .collect()
}

fn decode_text(data: &[u8]) -> Option<String> {
    let units = data
        .chunks_exact(2)
        .map(|pair| u16::from_le_bytes([pair[0], pair[1]]))
        .take_while(|&unit| unit != 0);
    let units: Vec<u16> = units.collect();
    data.len()
        .is_multiple_of(2)
        .then(|| String::from_utf16_lossy(&units).replace("\r\n", "\n"))
}

/// What the app has to do.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Event {
    /// A program in Windows pastes. Answer with `Pasteboard::answer`, once for each.
    Wanted(Kind),
    /// Something was copied in Windows.
    Copied(Kind, Vec<u8>),
}

type Send = Arc<dyn Fn(ClipboardMessage) + std::marker::Send + Sync>;

struct Shared {
    mode: ClipboardMode,
    send: Send,
    waker: ClipboardWaker,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    ready: bool,
    text: bool,
    image: bool,
    /// What Windows wants and did not get yet, in order.
    wanted: VecDeque<ClipboardFormatId>,
    /// What Windows was asked for.
    awaited: VecDeque<ClipboardFormatId>,
    events: VecDeque<Event>,
}

impl State {
    fn formats(&self) -> Vec<ClipboardFormat> {
        let mut formats = Vec::new();
        if self.text {
            formats.push(ClipboardFormat::new(ClipboardFormatId::CF_UNICODETEXT));
        }
        if self.image {
            formats.push(ClipboardFormat::new(ClipboardFormatId::CF_DIB));
            formats.push(ClipboardFormat::new(ClipboardFormatId::CF_DIBV5));
        }
        if !formats.is_empty() {
            formats.push(
                ClipboardFormat::new(EXCLUDE).with_name(ClipboardFormatName::EXCLUDE_FROM_MONITORS),
            );
        }
        formats
    }

    fn has(&self, kind: Kind) -> bool {
        match kind {
            Kind::Text => self.text,
            Kind::Image => self.image,
        }
    }
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn respond(&self, data: Option<Vec<u8>>) {
        let response = match data {
            Some(data) if data.len() <= LIMIT => FormatDataResponse::new_data(data),
            _ => FormatDataResponse::new_error(),
        };
        (self.send)(ClipboardMessage::SendFormatData(response.into_owned()));
    }

    fn notify(&self, event: Event) {
        self.state().events.push_back(event);
        self.waker.wake();
    }
}

/// The app's side, on the main thread.
pub(crate) struct Pasteboard(Arc<Shared>);

pub(crate) fn open(
    mode: ClipboardMode,
    sender: RdpInputSender,
    waker: ClipboardWaker,
) -> Option<(
    Pasteboard,
    Box<dyn CliprdrBackendFactory + std::marker::Send>,
)> {
    (mode != ClipboardMode::Off).then(|| {
        let send = move |message| {
            let _ = sender.send_clipboard(message);
        };
        let pasteboard = Pasteboard::new(mode, Arc::new(send), waker);
        let factory = Factory(pasteboard.0.clone());
        (pasteboard, Box::new(factory) as Box<_>)
    })
}

impl Pasteboard {
    fn new(mode: ClipboardMode, send: Send, waker: ClipboardWaker) -> Self {
        Self(Arc::new(Shared {
            mode,
            send,
            waker,
            state: Mutex::default(),
        }))
    }

    /// Everything happens in `next`.
    pub(crate) fn poll(&mut self) {}

    pub(crate) fn next(&mut self) -> Option<Event> {
        self.0.state().events.pop_front()
    }

    /// Something else was copied on iOS.
    pub(crate) fn offer(&mut self, text: bool, image: bool) {
        let formats = {
            let mut state = self.0.state();
            state.text = text;
            state.image = image && self.0.mode == ClipboardMode::Full;
            if !state.ready {
                return;
            }
            state.formats()
        };
        // Windows keeps its own clipboard when there is nothing it could take.
        if !formats.is_empty() {
            (self.0.send)(ClipboardMessage::SendInitiateCopy(formats));
        }
    }

    /// Answers the first `Event::Wanted` without an answer. `None` if the user refused, or
    /// something else was copied since.
    pub(crate) fn answer(&mut self, data: Option<&[u8]>) {
        let Some(format) = self.0.state().wanted.pop_front() else {
            return;
        };
        self.0
            .respond(data.and_then(|data| Kind::encode(format, data)));
    }
}

struct Factory(Arc<Shared>);

impl CliprdrBackendFactory for Factory {
    fn build_cliprdr_backend(&self) -> Box<dyn CliprdrBackend> {
        // Each connection starts over, and gets no answers meant for the last one.
        let mut state = self.0.state();
        *state = State {
            text: state.text,
            image: state.image,
            ..State::default()
        };
        Box::new(Backend(self.0.clone()))
    }
}

/// The session's side.
struct Backend(Arc<Shared>);

impl fmt::Debug for Backend {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Backend")
    }
}

ironrdp::core::impl_as_any!(Backend);

impl CliprdrBackend for Backend {
    fn temporary_directory(&self) -> &str {
        ".cliprdr"
    }

    fn client_capabilities(&self) -> ClipboardGeneralCapabilityFlags {
        ClipboardGeneralCapabilityFlags::empty()
    }

    fn on_process_negotiated_capabilities(&mut self, _: ClipboardGeneralCapabilityFlags) {}

    fn on_ready(&mut self) {
        self.0.state().ready = true;
    }

    fn on_request_format_list(&mut self) {
        // Windows waits for this list, even if it is empty.
        let formats = self.0.state().formats();
        (self.0.send)(ClipboardMessage::SendInitiateCopy(formats));
    }

    fn on_remote_copy(&mut self, formats: &[ClipboardFormat]) {
        let has = |id| formats.iter().any(|format| format.id == id);
        // Pictures of text, as spreadsheets offer them too, are of less use than the text.
        let format = if has(ClipboardFormatId::CF_UNICODETEXT) {
            ClipboardFormatId::CF_UNICODETEXT
        } else if self.0.mode != ClipboardMode::Full {
            return;
        } else if has(ClipboardFormatId::CF_DIBV5) {
            ClipboardFormatId::CF_DIBV5
        } else if has(ClipboardFormatId::CF_DIB) {
            ClipboardFormatId::CF_DIB
        } else {
            return;
        };
        self.0.state().awaited.push_back(format);
        // Not only when it is pasted: iOS may have suspended the app by then.
        (self.0.send)(ClipboardMessage::SendInitiatePaste(format));
    }

    fn on_format_data_request(&mut self, request: FormatDataRequest) {
        let format = request.format;
        if format == EXCLUDE {
            // Only the presence of this format counts.
            return self.0.respond(Some(vec![0; 4]));
        }
        let kind = Kind::of(format).filter(|&kind| self.0.state().has(kind));
        match kind {
            Some(kind) => {
                self.0.state().wanted.push_back(format);
                self.0.notify(Event::Wanted(kind));
            }
            None => self.0.respond(None),
        }
    }

    fn on_format_data_response(&mut self, response: FormatDataResponse<'_>) {
        let Some(format) = self.0.state().awaited.pop_front() else {
            return;
        };
        if response.is_error() || response.data().len() > LIMIT {
            return;
        }
        if let (Some(kind), Some(data)) = (Kind::of(format), Kind::decode(format, response.data()))
        {
            self.0.notify(Event::Copied(kind, data));
        }
    }

    fn on_file_contents_request(&mut self, request: FileContentsRequest) {
        (self.0.send)(ClipboardMessage::SendFileContentsResponse(
            FileContentsResponse::new_error(request.stream_id),
        ));
    }

    fn on_file_contents_response(&mut self, _: FileContentsResponse<'_>) {}
    fn on_lock(&mut self, _: LockDataId) {}
    fn on_unlock(&mut self, _: LockDataId) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::{Receiver, channel};

    const TEXT: ClipboardFormatId = ClipboardFormatId::CF_UNICODETEXT;
    const DIB: ClipboardFormatId = ClipboardFormatId::CF_DIB;

    fn connected(
        mode: ClipboardMode,
    ) -> (
        Pasteboard,
        Box<dyn CliprdrBackend>,
        Receiver<ClipboardMessage>,
    ) {
        let (sender, sent) = channel();
        let sender = Mutex::new(sender);
        let send = Arc::new(move |message| sender.lock().unwrap().send(message).unwrap());
        let pasteboard = Pasteboard::new(mode, send, ClipboardWaker::new(None));
        let mut backend = Factory(pasteboard.0.clone()).build_cliprdr_backend();
        backend.on_ready();
        (pasteboard, backend, sent)
    }

    fn ids(message: ClipboardMessage) -> Vec<ClipboardFormatId> {
        match message {
            ClipboardMessage::SendInitiateCopy(formats) => {
                formats.iter().map(|format| format.id).collect()
            }
            other => panic!("unexpected {other:?}"),
        }
    }

    fn answered(sent: &Receiver<ClipboardMessage>) -> Option<Vec<u8>> {
        match sent.try_recv().unwrap() {
            ClipboardMessage::SendFormatData(response) => {
                (!response.is_error()).then(|| response.data().to_vec())
            }
            other => panic!("unexpected {other:?}"),
        }
    }

    #[test]
    fn ios_is_read_only_when_windows_pastes() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        pasteboard.offer(true, false);
        assert_eq!(ids(sent.try_recv().unwrap()), [TEXT, EXCLUDE]);
        assert_eq!(pasteboard.next(), None);
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        assert_eq!(pasteboard.next(), Some(Event::Wanted(Kind::Text)));
        assert!(sent.try_recv().is_err());
        pasteboard.answer(Some("a\né".as_bytes()));
        let expected: Vec<u8> = "a\r\né\0"
            .encode_utf16()
            .flat_map(u16::to_le_bytes)
            .collect();
        assert_eq!(answered(&sent), Some(expected));
        // The user can refuse, and Windows still gets an answer.
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        pasteboard.answer(None);
        assert_eq!(answered(&sent), None);
        // Nothing was asked, so nothing is sent.
        pasteboard.answer(Some(b"late"));
        assert!(sent.try_recv().is_err());
        // What is not there is refused at once.
        backend.on_format_data_request(FormatDataRequest { format: DIB });
        assert_eq!(answered(&sent), None);
    }

    #[test]
    fn what_windows_copies_arrives() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        backend.on_remote_copy(&[ClipboardFormat::new(DIB), ClipboardFormat::new(TEXT)]);
        assert!(matches!(
            sent.try_recv().unwrap(),
            ClipboardMessage::SendInitiatePaste(TEXT)
        ));
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("x\ny")));
        assert_eq!(
            pasteboard.next(),
            Some(Event::Copied(Kind::Text, b"x\ny".to_vec()))
        );
        // Answers that nobody asked for and errors are dropped.
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("z")));
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        backend.on_format_data_response(FormatDataResponse::new_error());
        assert_eq!(pasteboard.next(), None);
    }

    #[test]
    fn text_mode_shares_no_images() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Text);
        pasteboard.offer(false, true);
        backend.on_remote_copy(&[ClipboardFormat::new(DIB)]);
        assert!(sent.try_recv().is_err());
        backend.on_request_format_list();
        assert!(ids(sent.try_recv().unwrap()).is_empty());
    }

    #[test]
    fn a_new_connection_offers_again_and_forgets_old_requests() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        pasteboard.offer(true, false);
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        let mut backend = Factory(pasteboard.0.clone()).build_cliprdr_backend();
        assert_eq!(pasteboard.next(), None);
        sent.try_iter().for_each(drop);
        pasteboard.answer(Some(b"for the last connection"));
        assert!(sent.try_recv().is_err());
        backend.on_request_format_list();
        assert_eq!(ids(sent.try_recv().unwrap()), [TEXT, EXCLUDE]);
    }
}
