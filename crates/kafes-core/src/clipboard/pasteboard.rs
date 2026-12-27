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

/// How often a list that Windows refused is sent again. It can refuse one while its own
/// clipboard is in use.
const RETRIES: u8 = 3;

/// The most requests that wait for the app. Windows makes one at a time.
const REQUESTS: usize = 16;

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

/// The last copy counts, on whichever side it was. Everything else is out of date.
#[derive(Default)]
struct State {
    ready: bool,
    /// Whether something was copied on iOS since Windows got its first list.
    unsent: bool,
    /// Whether Windows should have the list of iOS, and nothing was copied there since.
    offered: bool,
    /// How many lists in a row Windows refused.
    refused: u8,
    /// Counts what was copied on both sides.
    copies: u64,
    /// What the pasteboard of iOS has.
    text: bool,
    image: bool,
    /// What Windows gets next, in the order of its requests: answers do not say what they are for.
    replies: VecDeque<Reply>,
    /// The number of the last request, and those that the app took and has yet to answer. Some
    /// can be refused by then.
    requests: u64,
    taken: VecDeque<u64>,
    /// What Windows was asked for. Only one at a time, as answers do not say what they are for.
    awaited: Option<Awaited>,
    /// What to ask Windows for next: it was copied while an answer was awaited, or before
    /// Windows takes requests.
    next: Option<ClipboardFormatId>,
    events: VecDeque<Event>,
}

enum Reply {
    /// From the app, for the request with this number.
    Wanted(u64, ClipboardFormatId),
    Known(Option<Vec<u8>>),
}

struct Awaited {
    format: ClipboardFormatId,
    /// Whether something else was copied since. The answer still has to come.
    stale: bool,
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

    /// Something was copied on either side, so nothing from before may replace it.
    fn supersede(&mut self) {
        self.copies += 1;
        if let Some(awaited) = &mut self.awaited {
            awaited.stale = true;
        }
        self.next = None;
        self.events
            .retain(|event| !matches!(event, Event::Copied(..)));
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

    /// The first list, which Windows waits for even if it is empty. Call with the state locked.
    fn announce(&self, state: &mut State) {
        state.unsent = false;
        // Even a retry must finish the handshake, but a newer copy in Windows takes priority.
        let formats = if state.copies == 0 || state.offered {
            state.offered = true;
            state.formats()
        } else {
            Vec::new()
        };
        (self.send)(ClipboardMessage::SendInitiateCopy(formats));
    }

    /// Refuses everything that waits for the app. Call with the state locked.
    fn refuse(&self, state: &mut State) {
        state
            .events
            .retain(|event| !matches!(event, Event::Wanted(_)));
        for reply in &mut state.replies {
            if matches!(reply, Reply::Wanted(..)) {
                *reply = Reply::Known(None);
            }
        }
        self.send_replies(state);
    }

    /// Sends what is known up to the next request that waits for the app.
    fn send_replies(&self, state: &mut State) {
        while let Some(Reply::Known(_)) = state.replies.front() {
            if let Some(Reply::Known(data)) = state.replies.pop_front() {
                self.respond(data);
            }
        }
    }

    fn reply(&self, state: &mut State, data: Option<Vec<u8>>) {
        state.replies.push_back(Reply::Known(data));
        self.send_replies(state);
    }

    /// Call with the state locked, as for `request`.
    fn offer(&self, state: &State) {
        let formats = state.formats();
        // Windows keeps its own clipboard when there is nothing it could take.
        if !formats.is_empty() {
            (self.send)(ClipboardMessage::SendInitiateCopy(formats));
        }
    }

    fn respond(&self, data: Option<Vec<u8>>) {
        let response = match data {
            Some(data) if data.len() <= LIMIT => FormatDataResponse::new_data(data),
            _ => FormatDataResponse::new_error(),
        };
        (self.send)(ClipboardMessage::SendFormatData(response.into_owned()));
    }

    /// Call with the state locked, so that the messages keep the order of the copies.
    fn request(&self, state: &mut State, format: ClipboardFormatId) {
        state.awaited = Some(Awaited {
            format,
            stale: false,
        });
        // Not only when it is pasted: iOS may have suspended the app by then.
        (self.send)(ClipboardMessage::SendInitiatePaste(format));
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
        let mut state = self.0.state();
        let event = state.events.pop_front();
        if let Some(Event::Copied(kind, _)) = &event {
            // The app puts it on the pasteboard, which a new connection offers.
            state.text = *kind == Kind::Text;
            state.image = *kind == Kind::Image;
        }
        if let Some(Event::Wanted(_)) = &event {
            let next = state.replies.iter().find_map(|reply| match reply {
                Reply::Wanted(number, _) if !state.taken.contains(number) => Some(*number),
                _ => None,
            });
            state.taken.extend(next);
        }
        event
    }

    /// Something else was copied on iOS.
    pub(crate) fn offer(&mut self, text: bool, image: bool) {
        let mut state = self.0.state();
        state.text = text;
        state.image = image && self.0.mode == ClipboardMode::Full;
        state.supersede();
        state.offered = true;
        // What Windows wanted is gone, and it must not get this instead.
        self.0.refuse(&mut state);
        if state.ready {
            self.0.offer(&state);
        } else if state.refused > RETRIES {
            // Nothing else is on its way.
            state.refused = 0;
            self.0.announce(&mut state);
        } else {
            state.unsent = true;
        }
    }

    /// Answers the first `Event::Wanted` that `next` gave and that has no answer. `None` if the user refused, or
    /// something else was copied since.
    pub(crate) fn answer(&mut self, data: Option<&[u8]>) {
        let (number, format) = {
            let mut state = self.0.state();
            let Some(number) = state.taken.pop_front() else {
                return;
            };
            let format = state.replies.iter().find_map(|reply| match reply {
                Reply::Wanted(found, format) if *found == number => Some(*format),
                _ => None,
            });
            // It was refused meanwhile.
            let Some(format) = format else {
                return;
            };
            (number, format)
        };
        // Without the lock, as a large picture takes a moment.
        let mut data = Some(data.and_then(|data| Kind::encode(format, data)));
        let mut state = self.0.state();
        for reply in &mut state.replies {
            if matches!(reply, Reply::Wanted(found, _) if *found == number) {
                *reply = Reply::Known(data.take().flatten());
            }
        }
        self.0.send_replies(&mut state);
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
            requests: state.requests,
            taken: std::mem::take(&mut state.taken),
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

    fn max_message_size(&self) -> Option<usize> {
        // Before a message is put together, and with its header.
        Some(LIMIT + 8)
    }

    fn client_capabilities(&self) -> ClipboardGeneralCapabilityFlags {
        ClipboardGeneralCapabilityFlags::empty()
    }

    fn on_process_negotiated_capabilities(&mut self, _: ClipboardGeneralCapabilityFlags) {}

    fn on_ready(&mut self) {
        let mut state = self.0.state();
        state.ready = true;
        if std::mem::take(&mut state.unsent) {
            self.0.offer(&state);
        }
        if let Some(next) = state.next.take() {
            self.0.request(&mut state, next);
        }
    }

    fn on_request_format_list(&mut self) {
        self.0.announce(&mut self.0.state());
    }

    fn on_format_list_response(&mut self, ok: bool) {
        let mut state = self.0.state();
        if ok {
            state.refused = 0;
            return;
        }
        state.refused = state.refused.saturating_add(1);
        // Once connected, a list that was refused must not replace a later copy in Windows.
        if state.refused <= RETRIES && (state.offered || !state.ready) {
            self.0.announce(&mut state);
        }
    }

    fn on_remote_copy(&mut self, formats: &[ClipboardFormat]) {
        let has = |id| formats.iter().any(|format| format.id == id);
        // Pictures of text, as spreadsheets offer them too, are of less use than the text.
        let images = self.0.mode == ClipboardMode::Full;
        let format = if has(ClipboardFormatId::CF_UNICODETEXT) {
            Some(ClipboardFormatId::CF_UNICODETEXT)
        } else {
            // The first one is what the program copied. Windows makes the other one from it, and
            // can damage the picture.
            let mut offered = formats.iter().map(|format| format.id);
            offered.find(|&id| images && Kind::of(id) == Some(Kind::Image))
        };
        let mut state = self.0.state();
        state.supersede();
        state.offered = false;
        state.unsent = false;
        // Nobody pastes the last copy of iOS any more, which it would ask the user about.
        self.0.refuse(&mut state);
        match format {
            Some(format) if state.ready && state.awaited.is_none() => {
                self.0.request(&mut state, format)
            }
            format => state.next = format,
        }
    }

    fn on_format_data_request(&mut self, request: FormatDataRequest) {
        let format = request.format;
        // Locked until both queues have it, so that a new copy refuses it as a whole.
        let mut state = self.0.state();
        if state.replies.len() >= REQUESTS {
            self.0.refuse(&mut state);
        }
        if format == EXCLUDE {
            // Only the presence of this format counts.
            return self.0.reply(&mut state, Some(vec![0; 4]));
        }
        // A request can cross a copy in Windows, whose text the pasteboard gets by then.
        match Kind::of(format).filter(|&kind| state.offered && state.has(kind)) {
            Some(kind) => {
                state.requests += 1;
                let number = state.requests;
                state.replies.push_back(Reply::Wanted(number, format));
                state.events.push_back(Event::Wanted(kind));
                drop(state);
                self.0.waker.wake();
            }
            None => self.0.reply(&mut state, None),
        }
    }

    fn on_format_data_response(&mut self, response: FormatDataResponse<'_>) {
        let (format, copies) = {
            let mut state = self.0.state();
            let Some(Awaited { format, stale }) = state.awaited.take() else {
                return;
            };
            if let Some(next) = state.next.take() {
                self.0.request(&mut state, next);
            }
            if stale {
                return;
            }
            (format, state.copies)
        };
        if response.is_error() || response.data().len() > LIMIT {
            return;
        }
        if let (Some(kind), Some(data)) = (Kind::of(format), Kind::decode(format, response.data()))
        {
            // It takes a moment to decode a large picture.
            let mut state = self.0.state();
            if state.copies != copies {
                return;
            }
            state.events.push_back(Event::Copied(kind, data));
            drop(state);
            self.0.waker.wake();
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
        assert_eq!(pasteboard.next(), Some(Event::Wanted(Kind::Text)));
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

    fn asked(sent: &Receiver<ClipboardMessage>) -> ClipboardFormatId {
        match sent.try_recv().unwrap() {
            ClipboardMessage::SendInitiatePaste(format) => format,
            other => panic!("unexpected {other:?}"),
        }
    }

    #[test]
    fn windows_is_asked_for_one_thing_at_a_time_and_only_the_last_one_arrives() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        assert_eq!(asked(&sent), TEXT);
        // Any number of copies while Windows does not answer.
        for _ in 0..100 {
            backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
            backend.on_remote_copy(&[ClipboardFormat::new(DIB)]);
        }
        assert!(sent.try_recv().is_err());
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("old")));
        assert_eq!(pasteboard.next(), None);
        assert_eq!(asked(&sent), DIB);
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        backend.on_format_data_response(FormatDataResponse::new_error());
        assert_eq!(asked(&sent), TEXT);
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("new")));
        assert_eq!(
            pasteboard.next(),
            Some(Event::Copied(Kind::Text, b"new".to_vec()))
        );
        assert!(sent.try_recv().is_err());
    }

    #[test]
    fn a_copy_on_ios_is_not_replaced_by_an_older_one_from_windows() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        // Before Windows answers.
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        pasteboard.offer(true, false);
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("old")));
        assert_eq!(pasteboard.next(), None);
        // Before the app takes the answer.
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("old")));
        pasteboard.offer(true, false);
        assert_eq!(pasteboard.next(), None);
        // The next one from Windows arrives again.
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("new")));
        assert!(matches!(pasteboard.next(), Some(Event::Copied(..))));
        drop(sent);
    }

    #[test]
    fn a_request_does_not_get_what_was_copied_after_it() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        pasteboard.offer(true, false);
        sent.try_iter().for_each(drop);
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        pasteboard.offer(true, false);
        assert_eq!(answered(&sent), None);
        assert_eq!(ids(sent.try_recv().unwrap()), [TEXT, EXCLUDE]);
        assert_eq!(pasteboard.next(), None);
        pasteboard.answer(Some(b"new"));
        assert!(sent.try_recv().is_err());
    }

    #[test]
    fn answers_keep_the_order_of_the_requests() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        pasteboard.offer(true, false);
        sent.try_iter().for_each(drop);
        for format in [TEXT, EXCLUDE, DIB, TEXT] {
            backend.on_format_data_request(FormatDataRequest { format });
        }
        assert!(sent.try_recv().is_err());
        assert_eq!(pasteboard.next(), Some(Event::Wanted(Kind::Text)));
        pasteboard.answer(Some(b"a"));
        assert_eq!(answered(&sent), Some(encode_text("a")));
        assert_eq!(answered(&sent), Some(vec![0; 4]));
        assert_eq!(answered(&sent), None);
        assert_eq!(pasteboard.next(), Some(Event::Wanted(Kind::Text)));
        pasteboard.answer(Some(b"b"));
        assert_eq!(answered(&sent), Some(encode_text("b")));
    }

    #[test]
    fn a_copy_in_windows_ends_a_paste_from_ios() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        pasteboard.offer(true, false);
        sent.try_iter().for_each(drop);
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        assert_eq!(answered(&sent), None);
        assert_eq!(asked(&sent), TEXT);
        assert_eq!(pasteboard.next(), None, "iOS is not read");
        // The same if the request comes only now, or once the pasteboard has the new copy.
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        assert_eq!(answered(&sent), None);
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("new")));
        assert!(matches!(pasteboard.next(), Some(Event::Copied(..))));
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        assert_eq!(answered(&sent), None);
        assert_eq!(pasteboard.next(), None);
    }

    #[test]
    fn a_late_answer_is_not_for_a_newer_request() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        pasteboard.offer(true, false);
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        assert_eq!(pasteboard.next(), Some(Event::Wanted(Kind::Text)));
        // While the app reads the pasteboard, too many others come.
        for _ in 0..REQUESTS {
            backend.on_format_data_request(FormatDataRequest { format: TEXT });
        }
        sent.try_iter().for_each(drop);
        pasteboard.answer(Some(b"late"));
        assert!(sent.try_recv().is_err());
        assert_eq!(pasteboard.next(), Some(Event::Wanted(Kind::Text)));
        // The same with another connection.
        let mut backend = Factory(pasteboard.0.clone()).build_cliprdr_backend();
        backend.on_request_format_list();
        sent.try_iter().for_each(drop);
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        pasteboard.answer(Some(b"for the last connection"));
        assert!(sent.try_recv().is_err());
        assert_eq!(pasteboard.next(), Some(Event::Wanted(Kind::Text)));
        pasteboard.answer(Some(b"new"));
        assert_eq!(answered(&sent), Some(encode_text("new")));
    }

    #[test]
    fn a_picture_comes_in_the_format_it_was_copied_in() {
        const DIBV5: ClipboardFormatId = ClipboardFormatId::CF_DIBV5;
        for (offered, expected) in [([DIB, DIBV5], DIB), ([DIBV5, DIB], DIBV5)] {
            let (_, mut backend, sent) = connected(ClipboardMode::Full);
            backend.on_remote_copy(&offered.map(ClipboardFormat::new));
            assert_eq!(asked(&sent), expected);
        }
    }

    #[test]
    fn requests_do_not_pile_up() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        pasteboard.offer(true, false);
        sent.try_iter().for_each(drop);
        for _ in 0..1000 {
            backend.on_format_data_request(FormatDataRequest { format: TEXT });
        }
        let waiting = std::iter::from_fn(|| pasteboard.next()).count();
        assert!(waiting <= REQUESTS);
        assert_eq!(
            sent.try_iter().count() + waiting,
            1000,
            "each gets an answer"
        );
    }

    #[test]
    fn a_new_connection_offers_what_came_from_windows() {
        let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
        pasteboard.offer(false, true);
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("x")));
        assert!(matches!(
            pasteboard.next(),
            Some(Event::Copied(Kind::Text, _))
        ));
        let mut backend = Factory(pasteboard.0.clone()).build_cliprdr_backend();
        sent.try_iter().for_each(drop);
        backend.on_request_format_list();
        assert_eq!(ids(sent.try_recv().unwrap()), [TEXT, EXCLUDE]);
    }

    #[test]
    fn what_is_copied_while_connecting_is_offered_once_ready() {
        let (mut pasteboard, _, sent) = connected(ClipboardMode::Full);
        let mut backend = Factory(pasteboard.0.clone()).build_cliprdr_backend();
        backend.on_request_format_list();
        assert!(ids(sent.try_recv().unwrap()).is_empty());
        pasteboard.offer(true, false);
        assert!(sent.try_recv().is_err());
        backend.on_ready();
        assert_eq!(ids(sent.try_recv().unwrap()), [TEXT, EXCLUDE]);
    }

    #[test]
    fn what_windows_copies_while_connecting_is_asked_for_once_ready() {
        let (mut pasteboard, _, sent) = connected(ClipboardMode::Full);
        let mut backend = Factory(pasteboard.0.clone()).build_cliprdr_backend();
        backend.on_request_format_list();
        pasteboard.offer(true, false);
        sent.try_iter().for_each(drop);
        // IronRDP refuses requests until then, without an answer.
        backend.on_remote_copy(&[ClipboardFormat::new(DIB)]);
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        assert!(sent.try_recv().is_err());
        backend.on_ready();
        assert_eq!(asked(&sent), TEXT);
        assert!(
            sent.try_recv().is_err(),
            "the older copy of iOS is not offered"
        );
        backend.on_format_data_response(FormatDataResponse::new_data(encode_text("new")));
        assert_eq!(
            pasteboard.next(),
            Some(Event::Copied(Kind::Text, b"new".to_vec()))
        );
    }

    #[test]
    fn pictures_keep_their_pixels_both_ways() {
        // Red and blue, as Windows has them.
        let pixels = [0, 0, 255, 255, 255, 0, 0, 255];
        let mut dib = vec![0; 40];
        for (at, value) in [(0, 40), (4, 2), (8, 1), (12, 1), (14, 32), (20, 8)] {
            dib[at] = value;
        }
        dib.extend(pixels);
        let png = bitmap::dib_to_png(&dib).unwrap();
        for format in [DIB, ClipboardFormatId::CF_DIBV5] {
            let (mut pasteboard, mut backend, sent) = connected(ClipboardMode::Full);
            pasteboard.offer(false, true);
            sent.try_recv().unwrap();
            backend.on_format_data_request(FormatDataRequest { format });
            assert_eq!(pasteboard.next(), Some(Event::Wanted(Kind::Image)));
            pasteboard.answer(Some(&png));
            let data = answered(&sent).unwrap();
            assert!(data.ends_with(&pixels), "{data:?}");
            backend.on_remote_copy(&[ClipboardFormat::new(format)]);
            assert_eq!(asked(&sent), format);
            backend.on_format_data_response(FormatDataResponse::new_data(data));
            let Some(Event::Copied(Kind::Image, copy)) = pasteboard.next() else {
                panic!("no picture");
            };
            assert!(bitmap::png_to_cf_dib(&copy).unwrap().ends_with(&pixels));
        }
    }

    #[test]
    fn retrying_the_first_list_does_not_replace_a_newer_windows_copy() {
        let (mut pasteboard, _, sent) = connected(ClipboardMode::Full);
        let mut backend = Factory(pasteboard.0.clone()).build_cliprdr_backend();
        pasteboard.offer(true, false);
        backend.on_request_format_list();
        assert_eq!(ids(sent.try_recv().unwrap()), [TEXT, EXCLUDE]);
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        backend.on_format_list_response(false);
        assert!(ids(sent.try_recv().unwrap()).is_empty());
        backend.on_ready();
        assert_eq!(asked(&sent), TEXT);
        backend.on_format_data_request(FormatDataRequest { format: TEXT });
        assert_eq!(answered(&sent), None);
        assert_eq!(pasteboard.next(), None);
    }

    #[test]
    fn a_refused_list_is_sent_again_but_not_forever() {
        let (mut pasteboard, _, sent) = connected(ClipboardMode::Full);
        let mut backend = Factory(pasteboard.0.clone()).build_cliprdr_backend();
        backend.on_request_format_list();
        pasteboard.offer(true, false);
        for _ in 0..10 {
            backend.on_format_list_response(false);
        }
        let lists: Vec<_> = sent.try_iter().map(ids).collect();
        assert_eq!(lists.len(), 1 + usize::from(RETRIES));
        assert_eq!(lists[1], [TEXT, EXCLUDE], "the latest one");
        // The next copy is another chance.
        pasteboard.offer(true, false);
        assert_eq!(ids(sent.try_recv().unwrap()), [TEXT, EXCLUDE]);
        backend.on_ready();
        backend.on_format_list_response(true);
        assert!(sent.try_recv().is_err());
        // Windows has something newer by the time it refuses.
        backend.on_remote_copy(&[ClipboardFormat::new(TEXT)]);
        assert_eq!(asked(&sent), TEXT);
        backend.on_format_list_response(false);
        assert!(sent.try_recv().is_err());
        pasteboard.offer(true, false);
        assert_eq!(ids(sent.try_recv().unwrap()), [TEXT, EXCLUDE]);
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
