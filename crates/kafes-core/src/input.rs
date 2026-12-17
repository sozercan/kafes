//! Preserve input ordering while the RDP transport is busy. AppKit must never wait for it.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use ironrdp::client::rdp::{RdpInputEvent, RdpInputSender};
use ironrdp::input::{Database, Operation, WheelRotations};
use tokio::sync::{Notify, mpsc::error::TrySendError};

const LIMIT: usize = 4096;

pub(crate) enum Input {
    Operations(Vec<Operation>),
    Release,
    Event(RdpInputEvent),
}

impl Input {
    fn is_motion(&self) -> bool {
        matches!(self, Self::Operations(ops) if matches!(ops.as_slice(), [Operation::MouseMove(_)]))
    }
}

struct State {
    database: Database,
    pending: VecDeque<Input>,
}

pub(crate) struct InputQueue {
    sender: RdpInputSender,
    state: Mutex<State>,
    retry: Notify,
}

impl InputQueue {
    pub(crate) fn new(sender: RdpInputSender) -> Self {
        Self {
            sender,
            state: Mutex::new(State {
                database: Database::new(),
                pending: VecDeque::new(),
            }),
            retry: Notify::new(),
        }
    }

    pub(crate) fn push(&self, item: Input) -> bool {
        let mut state = self.state.lock().expect("input lock");
        if item.is_motion() && state.pending.back().is_some_and(Input::is_motion) {
            state.pending.pop_back();
        }
        // A disconnected transport must not accumulate input indefinitely. If even
        // the retry queue fills, end the accepted stream with a release of all keys.
        if state.pending.len() >= LIMIT {
            if state.pending.len() == LIMIT && !matches!(state.pending.back(), Some(Input::Release))
            {
                tracing::warn!("Input backlog exhausted, releasing all held keys and buttons");
                state.pending.push_back(Input::Release);
            }
            return false;
        }
        state.pending.push_back(item);
        match self.flush(&mut state) {
            Err(TrySendError::Closed(_)) => false,
            Err(TrySendError::Full(_)) => {
                self.retry.notify_one();
                true
            }
            Ok(()) => true,
        }
    }

    // Only advance Database once there is a guaranteed place for the resulting events.
    fn flush(&self, state: &mut State) -> Result<(), TrySendError<()>> {
        while !state.pending.is_empty() {
            let permit = self.sender.try_reserve()?;
            let events = match state.pending.pop_front().unwrap() {
                Input::Event(event) => {
                    permit.send(event);
                    continue;
                }
                Input::Release => state.database.release_all(),
                Input::Operations(ops) => state.database.apply(ops),
            };
            if !events.is_empty() {
                permit.send(RdpInputEvent::FastPath(events));
            }
        }
        Ok(())
    }

    /// Runs on the session runtime. The sender only supports a nonblocking reserve.
    pub(crate) async fn run(self: Arc<Self>) {
        loop {
            self.retry.notified().await;
            loop {
                tokio::time::sleep(Duration::from_millis(4)).await;
                match self.flush(&mut self.state.lock().expect("input lock")) {
                    Ok(()) => break,
                    Err(TrySendError::Full(_)) => continue,
                    Err(TrySendError::Closed(_)) => return,
                }
            }
        }
    }

    pub(crate) fn wheel(&self, vertical: bool, mut units: i16) {
        if units == 0 {
            return;
        }
        // RDP carries a signed 9-bit delta. Keep whole notches together and
        // send the entire swipe sample in one FastPath batch (at most 137 events).
        let mut ops = Vec::with_capacity(usize::from(units.unsigned_abs()).div_ceil(240));
        while units != 0 {
            let step = units.clamp(-240, 240);
            ops.push(Operation::WheelRotations(WheelRotations {
                is_vertical: vertical,
                rotation_units: step,
            }));
            units -= step;
        }
        self.push(Input::Operations(ops));
    }

    pub(crate) fn text(&self, text: &str) {
        // Keep press/release pairs together, including both units of a surrogate pair.
        let mut chars = text.chars().peekable();
        while chars.peek().is_some() {
            let ops = chars
                .by_ref()
                .take(32)
                .flat_map(|ch| {
                    [
                        Operation::UnicodeKeyPressed(ch),
                        Operation::UnicodeKeyReleased(ch),
                    ]
                })
                .collect();
            if !self.push(Input::Operations(ops)) {
                break;
            }
        }
    }

    pub(crate) fn close(&self) {
        self.sender.request_close();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::input::{MousePosition, Scancode};
    use ironrdp::pdu::input::fast_path::FastPathInputEvent;
    use ironrdp::pdu::input::mouse::PointerFlags;

    #[tokio::test]
    async fn wheel_sample_arrives_in_one_batch_without_spilling_into_a_reversal() {
        let (tx, mut rx) = RdpInputSender::channel(1);
        let input = InputQueue::new(tx);
        input.wheel(true, 0);
        for (vertical, units) in [
            (true, 720),
            (true, -8),
            (false, i16::MIN),
            (false, i16::MAX),
        ] {
            input.wheel(vertical, units);
            let Some(RdpInputEvent::FastPath(events)) = rx.recv().await else {
                panic!("missing wheel input")
            };
            assert!(events.len() <= 137);
            let mut total = 0;
            for event in events {
                let FastPathInputEvent::MouseEvent(mouse) = event else {
                    panic!("expected wheel event")
                };
                assert_eq!(mouse.flags.contains(PointerFlags::VERTICAL_WHEEL), vertical);
                assert_eq!(
                    mouse.flags.contains(PointerFlags::HORIZONTAL_WHEEL),
                    !vertical
                );
                let step = mouse.number_of_wheel_rotation_units;
                assert!((-255..=255).contains(&step));
                assert_eq!(step.signum(), units.signum());
                total += i32::from(step);
            }
            assert_eq!(total, i32::from(units));
        }
    }

    #[tokio::test]
    async fn stalled_release_precedes_newer_input_and_motion_coalesces() {
        let (tx, mut rx) = RdpInputSender::channel(1);
        let input = Arc::new(InputQueue::new(tx));
        tokio::spawn(input.clone().run());
        let shift = Scancode::from_u8(false, 42);
        input.push(Input::Operations(vec![Operation::KeyPressed(shift)]));
        input.push(Input::Operations(vec![Operation::KeyReleased(shift)]));
        input.push(Input::Release);
        for x in 1..=500 {
            input.push(Input::Operations(vec![Operation::MouseMove(
                MousePosition { x, y: 5 },
            )]));
        }
        assert_eq!(input.state.lock().unwrap().pending.len(), 3);
        tokio::time::timeout(Duration::from_secs(2), async {
            for released in [false, true] {
                let Some(RdpInputEvent::FastPath(events)) = rx.recv().await else { panic!() };
                assert!(matches!(events[0], FastPathInputEvent::KeyboardEvent(flags,42) if flags.is_empty() != released));
            }
            let Some(RdpInputEvent::FastPath(events)) = rx.recv().await else { panic!() };
            assert!(matches!(&events[0], FastPathInputEvent::MouseEvent(mouse) if mouse.x_position == 500));
        }).await.unwrap();
    }

    #[tokio::test]
    async fn composed_text_survives_a_full_queue() {
        let (tx, mut rx) = RdpInputSender::channel(1);
        let input = Arc::new(InputQueue::new(tx));
        tokio::spawn(input.clone().run());
        input.text(&"é漢😀".repeat(100));
        let mut count = 0;
        tokio::time::timeout(Duration::from_secs(2), async {
            while count < 800 {
                let Some(RdpInputEvent::FastPath(events)) = rx.recv().await else {
                    panic!()
                };
                count += events.len();
            }
        })
        .await
        .unwrap();
        assert_eq!(count, 800);
    }
}
