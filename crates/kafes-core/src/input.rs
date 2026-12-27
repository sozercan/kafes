//! Preserve input ordering while the RDP transport is busy. AppKit must never wait for it.

use std::collections::{BTreeSet, VecDeque};
use std::sync::{Arc, Mutex};

use ironrdp::client::rdp::{RdpInputEvent, RdpInputSender};
use ironrdp::input::{Database, Operation, Scancode, WheelRotations};
use ironrdp::rdpei::contact::is_steady;
use ironrdp::rdpei::pdu::{TouchEventPdu, TouchFrame};
use tokio::sync::{Notify, mpsc::Permit, mpsc::error::TrySendError};

use crate::keymap;

const LIMIT: usize = 4096;

pub(crate) enum Input {
    Operations(Vec<Operation>),
    Wheel { vertical: bool, units: i16 },
    Release,
    Event(RdpInputEvent),
}

impl Input {
    fn is_motion(&self) -> bool {
        matches!(self, Self::Operations(ops) if matches!(ops.as_slice(), [Operation::MouseMove(_)]))
    }

    fn presses(&self, key: Scancode) -> bool {
        matches!(self, Self::Operations(ops)
            if ops.iter().any(|op| matches!(op, Operation::KeyPressed(pressed) if *pressed == key)))
    }
}

/// If `next` can take the place of `last`: the time since the frame before both. Each can have
/// several frames, as iOS tells of all positions between two pictures at once.
fn replaced_by(last: &TouchEventPdu, next: &TouchEventPdu) -> Option<u64> {
    let moves = |event: &TouchEventPdu| {
        let mut contacts = event.frames.iter().flat_map(|frame| &frame.contacts);
        contacts.all(|contact| is_steady(contact.contact_flags))
    };
    // Fingers that only move are the same ones in each frame.
    let ids = |frame: &TouchFrame| -> BTreeSet<u8> {
        let contacts = frame.contacts.iter();
        contacts.map(|contact| contact.contact_id).collect()
    };
    let (before, after) = (last.frames.first()?, next.frames.first()?);
    (moves(last) && moves(next) && ids(before) == ids(after)).then(|| {
        let skipped = last.frames.iter().map(|frame| frame.frame_offset);
        skipped.fold(after.frame_offset, u64::saturating_add)
    })
}

struct State {
    database: Database,
    pending: VecDeque<Input>,
    /// The modifiers the user holds, whether or not their presses found room.
    held: Vec<Scancode>,
    /// Whether input was dropped, which leaves Windows without the modifiers in `held`.
    dropped: bool,
    /// Whether Windows should send pictures, until that was sent. Never dropped with input, or
    /// they could stay away.
    visible: Option<bool>,
}

impl State {
    fn note(&mut self, item: &Input) {
        match item {
            Input::Release => self.held.clear(),
            Input::Operations(ops) => {
                for op in ops {
                    match op {
                        Operation::KeyPressed(key) if keymap::is_modifier(*key) => {
                            if !self.held.contains(key) {
                                self.held.push(*key);
                            }
                        }
                        Operation::KeyReleased(key) => self.held.retain(|held| held != key),
                        _ => {}
                    }
                }
            }
            Input::Wheel { .. } | Input::Event(_) => {}
        }
    }

    /// Presses the modifiers again that the user still holds since input was dropped. Those
    /// that `next` presses itself need no help.
    fn restored(&self, next: &Input) -> Option<Input> {
        let keys = self.held.iter().filter(|key| !next.presses(**key));
        let presses: Vec<_> = keys.map(|key| Operation::KeyPressed(*key)).collect();
        (self.dropped && !presses.is_empty()).then_some(Input::Operations(presses))
    }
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
                held: Vec::new(),
                dropped: false,
                visible: None,
            }),
            retry: Notify::new(),
        }
    }

    pub(crate) fn push(&self, mut item: Input) -> bool {
        let mut state = self.state.lock().expect("input lock");
        state.note(&item);
        if item.is_motion() && state.pending.back().is_some_and(Input::is_motion) {
            state.pending.pop_back();
        }
        // Fingers that only move: the last positions are enough, with the time since the frame
        // before.
        if let (
            Some(Input::Event(RdpInputEvent::Touch(last))),
            Input::Event(RdpInputEvent::Touch(next)),
        ) = (state.pending.back(), &mut item)
            && let Some(time) = replaced_by(last, next)
        {
            next.frames[0].frame_offset = time;
            state.pending.pop_back();
        }
        // Only combine unsent samples. Never delay live input or merge across
        // direction changes, axis changes, pointer moves or key/button events.
        if let (
            Some(Input::Wheel {
                vertical: axis,
                units: previous,
            }),
            Input::Wheel { vertical, units },
        ) = (state.pending.back(), &mut item)
            && *axis == *vertical
            && previous.signum() == units.signum()
            && let Some(total) = previous.checked_add(*units)
        {
            *units = total;
            state.pending.pop_back();
        }
        // A disconnected transport must not accumulate input indefinitely. If even
        // the retry queue fills, end the accepted stream with a release of all keys.
        let restored = state.restored(&item);
        if state.pending.len() + usize::from(restored.is_some()) >= LIMIT {
            if state.pending.len() == LIMIT && !matches!(state.pending.back(), Some(Input::Release))
            {
                tracing::warn!("Input backlog exhausted, releasing all held keys and buttons");
                state.pending.push_back(Input::Release);
            }
            state.dropped = true;
            return false;
        }
        state.dropped = false;
        state.pending.extend(restored);
        state.pending.push_back(item);
        match self.flush(&mut state, None) {
            Err(TrySendError::Closed(_)) => false,
            Err(TrySendError::Full(_)) => {
                self.retry.notify_one();
                true
            }
            Ok(()) => true,
        }
    }

    /// Only the last call counts.
    pub(crate) fn set_visible(&self, visible: bool) {
        let mut state = self.state.lock().expect("input lock");
        state.visible = Some(visible);
        if let Err(TrySendError::Full(_)) = self.flush(&mut state, None) {
            self.retry.notify_one();
        }
    }

    // Only advance Database once there is a guaranteed place for the resulting events.
    fn flush(
        &self,
        state: &mut State,
        mut reserved: Option<Permit<'_, RdpInputEvent>>,
    ) -> Result<(), TrySendError<()>> {
        while state.visible.is_some() || !state.pending.is_empty() {
            let permit = match reserved.take() {
                Some(permit) => permit,
                None => self.sender.try_reserve()?,
            };
            if let Some(enabled) = state.visible.take() {
                permit.send(RdpInputEvent::DisplayUpdates { enabled });
                continue;
            }
            let events = match state.pending.pop_front().unwrap() {
                Input::Event(event) => {
                    permit.send(event);
                    continue;
                }
                Input::Release => state.database.release_all(),
                Input::Operations(ops) => state.database.apply(ops),
                Input::Wheel {
                    vertical,
                    mut units,
                } => {
                    // RDP carries a signed 9-bit delta. Keep whole notches
                    // together, with at most 137 events per FastPath batch.
                    state.database.apply(std::iter::from_fn(|| {
                        if units == 0 {
                            return None;
                        }
                        let step = units.clamp(-240, 240);
                        units -= step;
                        Some(Operation::WheelRotations(WheelRotations {
                            is_vertical: vertical,
                            rotation_units: step,
                        }))
                    }))
                }
            };
            if !events.is_empty() {
                permit.send(RdpInputEvent::FastPath(events));
            }
        }
        Ok(())
    }

    /// Wait for a free slot off the AppKit thread. Recheck the queue under the
    /// lock because a newer push may already have flushed the pending input.
    pub(crate) async fn run(self: Arc<Self>) {
        loop {
            self.retry.notified().await;
            loop {
                let Ok(permit) = self.sender.reserve().await else {
                    return;
                };
                match self.flush(&mut self.state.lock().expect("input lock"), Some(permit)) {
                    Ok(()) => break,
                    Err(TrySendError::Full(_)) => continue,
                    Err(TrySendError::Closed(_)) => return,
                }
            }
        }
    }

    pub(crate) fn wheel(&self, vertical: bool, units: i16) {
        if units != 0 {
            self.push(Input::Wheel { vertical, units });
        }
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
    use std::time::Duration;

    #[test]
    fn only_moving_fingers_make_room_for_newer_positions() {
        use ironrdp::rdpei::contact::{TouchFrameBuilder, TouchPhase};

        let (tx, _rx) = RdpInputSender::channel(1);
        let input = InputQueue::new(tx);
        // Nothing takes this, so that the rest waits.
        assert!(input.push(Input::Event(RdpInputEvent::DisplayUpdates {
            enabled: true
        })));
        let mut builder = TouchFrameBuilder::new(10);
        let mut touch = |id, phase, x, time| {
            builder.push(id, phase, x, 5, None, time);
            input.push(Input::Event(RdpInputEvent::Touch(
                builder.take_event(time).unwrap(),
            )));
        };
        touch(1, TouchPhase::Started, 0, 1000);
        touch(1, TouchPhase::Moved, 1, 2000);
        touch(1, TouchPhase::Moved, 2, 4000);
        touch(1, TouchPhase::Moved, 3, 7000);
        touch(2, TouchPhase::Started, 90, 8000);
        touch(1, TouchPhase::Moved, 4, 9000);
        touch(1, TouchPhase::Ended, 5, 9500);
        // Several positions at once, twice.
        for (first, time) in [(10, 10_000), (20, 13_000)] {
            builder.push(2, TouchPhase::Moved, first, 5, None, time);
            builder.push(2, TouchPhase::Moved, first + 1, 5, None, time + 1000);
            input.push(Input::Event(RdpInputEvent::Touch(
                builder.take_event(time + 1000).unwrap(),
            )));
        }
        let state = input.state.lock().unwrap();
        let frames: Vec<_> = state
            .pending
            .iter()
            .flat_map(|item| match item {
                Input::Event(RdpInputEvent::Touch(event)) => &event.frames,
                _ => panic!("only fingers wait"),
            })
            .map(|frame| {
                let contacts = frame.contacts.iter();
                let first = contacts.min_by_key(|contact| contact.contact_id);
                (first.unwrap().x, frame.contacts.len(), frame.frame_offset)
            })
            .collect();
        assert_eq!(
            frames,
            [
                (0, 1, 0),
                (3, 1, 6000),
                (3, 2, 1000),
                (4, 2, 1000),
                (4, 2, 500),
                (20, 1, 3500),
                (21, 1, 1000)
            ]
        );
    }

    #[tokio::test]
    async fn queued_input_resumes_as_soon_as_the_transport_frees_a_slot() {
        use std::task::{Context, Waker};

        let (tx, mut rx) = RdpInputSender::channel(1);
        let input = Arc::new(InputQueue::new(tx));
        let mut worker = std::pin::pin!(input.clone().run());
        let mut cx = Context::from_waker(Waker::noop());
        input.wheel(true, 120);
        input.wheel(true, -120);
        assert!(worker.as_mut().poll(&mut cx).is_pending());
        rx.try_recv().unwrap();
        assert!(worker.as_mut().poll(&mut cx).is_pending());
        let RdpInputEvent::FastPath(events) = rx.try_recv().expect("ready without a timer") else {
            panic!("expected wheel input");
        };
        assert!(
            matches!(&events[0], FastPathInputEvent::MouseEvent(mouse) if mouse.number_of_wheel_rotation_units == -120)
        );
    }

    #[tokio::test]
    async fn pictures_resume_even_if_input_was_dropped() {
        let (tx, mut rx) = RdpInputSender::channel(1);
        let input = InputQueue::new(tx);
        input.set_visible(false);
        // The transport is stuck with that one until long after the user came back.
        while input.push(Input::Event(RdpInputEvent::Close)) {}
        input.set_visible(true);
        input.set_visible(false);
        input.set_visible(true);
        let mut seen = Vec::new();
        while let Ok(event) = rx.try_recv() {
            if let RdpInputEvent::DisplayUpdates { enabled } = event {
                seen.push(enabled);
            }
            let _ = input.flush(&mut input.state.lock().unwrap(), None);
        }
        assert_eq!(seen, [false, true]);
    }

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
    async fn stalled_scroll_keeps_distance_and_input_boundaries() {
        let (tx, mut rx) = RdpInputSender::channel(1);
        let input = InputQueue::new(tx);
        input.wheel(true, 1); // Fill the transport.
        for _ in 0..1000 {
            input.wheel(true, 4);
        }
        input.wheel(true, -10);
        input.wheel(false, -20);
        input.push(Input::Release);
        input.wheel(false, -30);
        input.wheel(false, i16::MIN);
        let mut state = input.state.lock().unwrap();
        assert_eq!(state.pending.len(), 6);
        for (vertical, expected) in [
            (true, 1),
            (true, 4000),
            (true, -10),
            (false, -20),
            (false, -30),
            (false, -32768),
        ] {
            let RdpInputEvent::FastPath(events) = rx.try_recv().unwrap() else {
                panic!()
            };
            let mut total = 0;
            for event in events {
                let FastPathInputEvent::MouseEvent(mouse) = event else {
                    panic!()
                };
                assert_eq!(mouse.flags.contains(PointerFlags::VERTICAL_WHEEL), vertical);
                total += i32::from(mouse.number_of_wheel_rotation_units);
            }
            assert_eq!(total, expected);
            assert!(!matches!(
                input.flush(&mut state, None),
                Err(TrySendError::Closed(_))
            ));
        }
        assert!(state.pending.is_empty());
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
    async fn held_modifiers_come_back_after_an_overflow() {
        let press =
            |code| Input::Operations(vec![Operation::KeyPressed(Scancode::from_u8(false, code))]);
        let release =
            |code| Input::Operations(vec![Operation::KeyReleased(Scancode::from_u8(false, code))]);
        let (shift, ctrl, alt, a, b) = (0x2A, 0x1D, 0x38, 0x1E, 0x30);
        let (tx, mut rx) = RdpInputSender::channel(1);
        let input = InputQueue::new(tx);
        for code in [shift, alt] {
            assert!(input.push(press(code)));
        }
        while input.push(press(a)) {}
        // These find no room either. Alt goes up and Ctrl down meanwhile.
        assert!(!input.push(release(alt)));
        assert!(!input.push(press(ctrl)));

        let mut keys = Vec::new();
        let mut drain = || {
            while let Ok(RdpInputEvent::FastPath(events)) = rx.try_recv() {
                for event in events {
                    let FastPathInputEvent::KeyboardEvent(flags, code) = event else {
                        panic!()
                    };
                    keys.push((code, flags.is_empty()));
                }
                let _ = input.flush(&mut input.state.lock().unwrap(), None);
            }
            std::mem::take(&mut keys)
        };
        let before = drain();
        let mut released = before[before.len() - 3..].to_vec();
        released.sort_unstable();
        assert_eq!(released, [(a, false), (shift, false), (alt, false)]);

        assert!(input.push(press(b)));
        assert_eq!(drain(), [(shift, true), (ctrl, true), (b, true)]);
        // Once is enough.
        assert!(input.push(release(b)));
        assert!(input.push(release(ctrl)));
        assert_eq!(drain(), [(b, false), (ctrl, false)]);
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
