//! The clipboard of the Mac or iPhone, shared with Windows as far as the user allows.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

#[cfg(not(target_os = "ios"))]
mod mac;
#[cfg(any(target_os = "ios", test))]
#[cfg_attr(not(target_os = "ios"), allow(dead_code))]
pub(crate) mod pasteboard;

#[cfg(not(target_os = "ios"))]
pub(crate) use mac::{NativeClipboard, open};
#[cfg(target_os = "ios")]
pub(crate) use pasteboard::{Pasteboard as NativeClipboard, open};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClipboardMode {
    Off,
    Text,
    Full,
}

pub(crate) type Wake = Box<dyn Fn() + Send>;

/// Asks the app for one poll at a time.
#[derive(Clone)]
pub(crate) struct ClipboardWaker {
    wake: Arc<Mutex<Option<Wake>>>,
    asked: Arc<AtomicBool>,
}

impl ClipboardWaker {
    pub(crate) fn new(wake: Option<Wake>) -> Self {
        Self {
            wake: Arc::new(Mutex::new(wake)),
            asked: Arc::default(),
        }
    }

    fn wake(&self) {
        if self.asked.swap(true, Ordering::AcqRel) {
            return;
        }
        let wake = self.wake.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(wake) = &*wake {
            wake();
        }
    }

    /// Call before a poll, so that what comes in during it asks for another.
    pub(crate) fn rearm(&self) {
        self.asked.store(false, Ordering::Release);
    }

    /// Nothing is asked for after this returns.
    pub(crate) fn stop(&self) {
        *self.wake.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_app_is_asked_for_one_poll_at_a_time_until_the_session_ends() {
        let (asked, asks) = std::sync::mpsc::channel();
        let waker = ClipboardWaker::new(Some(Box::new(move || asked.send(()).unwrap())));
        waker.wake();
        waker.wake();
        assert_eq!(asks.try_iter().count(), 1);
        waker.rearm();
        waker.wake();
        assert_eq!(asks.try_iter().count(), 1);
        waker.rearm();
        waker.stop();
        waker.wake();
        assert_eq!(asks.try_iter().count(), 0);
    }
}
