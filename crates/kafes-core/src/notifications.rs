//! The notifications of Windows apps, from the helper that Kafes runs on the PC.

use ironrdp_core::impl_as_any;
use ironrdp_dvc::{
    DrdynvcClient, DvcChannelListener, DvcClientProcessor, DvcMessage, DvcProcessor,
};
use ironrdp_pdu::PduResult;
use kafes_helper::protocol::{CHANNEL, LARGEST};
pub use kafes_helper::protocol::{Message, Notification};
use tokio::sync::mpsc;
use tracing::{debug, info, warn};

/// More new notifications than a PC has at once, unless something there goes wrong.
const POSTED: usize = 64;
/// With room for the end of every notification that Windows keeps, as when the user clears them
/// all. The helper says so only once.
pub(crate) const WAITING: usize = 4096;

pub(crate) fn attach(channels: &mut DrdynvcClient, messages: mpsc::Sender<Message>) {
    channels.attach_listener(Listener(messages));
}

struct Listener(mpsc::Sender<Message>);

impl DvcChannelListener for Listener {
    fn channel_name(&self) -> &str {
        CHANNEL
    }

    fn create(&mut self, _channel_id: u32) -> Option<Box<dyn DvcClientProcessor>> {
        info!("The helper on the PC is ready");
        Some(Box::new(Processor(self.0.clone())))
    }
}

struct Processor(mpsc::Sender<Message>);

impl_as_any!(Processor);

impl DvcProcessor for Processor {
    fn channel_name(&self) -> &str {
        CHANNEL
    }

    fn max_message_size(&self) -> Option<usize> {
        Some(LARGEST)
    }

    fn start(&mut self, _channel_id: u32) -> PduResult<Vec<DvcMessage>> {
        Ok(Vec::new())
    }

    fn process(&mut self, _channel_id: u32, payload: &[u8]) -> PduResult<Vec<DvcMessage>> {
        match Message::decode(payload) {
            // The session does not wait for the Mac to show them.
            Some(message) => {
                let is_full = matches!(message, Message::Posted(_))
                    && self.0.max_capacity() - self.0.capacity() >= POSTED;
                if is_full || self.0.try_send(message).is_err() {
                    debug!("Dropped a notification, as too many are waiting");
                }
            }
            None => warn!("The helper on the PC sent something unexpected"),
        }
        Ok(Vec::new())
    }

    fn close(&mut self, _channel_id: u32) {
        info!("The helper on the PC is gone");
    }
}

impl DvcClientProcessor for Processor {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn too_many_new_notifications_do_not_hide_that_others_are_gone() {
        let (sender, mut waiting) = mpsc::channel(WAITING);
        let mut helper = Processor(sender);
        let mut send = |message: Message| {
            helper.process(1, &message.encode()).unwrap();
        };
        for id in 0..200 {
            send(Message::Posted(Notification {
                id,
                ..Notification::default()
            }));
        }
        for id in 0..200 {
            send(Message::Removed(id));
        }
        let mut posted = 0;
        let mut removed = 0;
        while let Ok(message) = waiting.try_recv() {
            match message {
                Message::Posted(_) => posted += 1,
                Message::Removed(_) => removed += 1,
                Message::Denied => unreachable!(),
            }
        }
        assert_eq!((posted, removed), (POSTED, 200));
    }
}
