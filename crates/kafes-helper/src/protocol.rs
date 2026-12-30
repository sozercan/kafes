//! Messages on a dynamic virtual channel of the Remote Desktop session, all from the helper.

/// The helper opens this channel. Kafes only listens for it when the user allows the helper.
pub const CHANNEL: &str = "KafesNotifications";

/// The first byte of every message. Kafes installs the helper it comes with, so both sides
/// always agree, except with a helper left from another version.
const VERSION: u8 = 1;

const POSTED: u8 = 1;
const REMOVED: u8 = 2;
const DENIED: u8 = 3;

/// The most bytes of each text. A Mac notification shows less than that.
const LIMITS: [usize; 4] = [256, 512, 512, 2048];

/// A header, an ID and the texts, each with its length.
pub const LARGEST: usize = 6 + LIMITS[0] + LIMITS[1] + LIMITS[2] + LIMITS[3] + 2 * LIMITS.len();

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Notification {
    /// Windows gives every notification of a session its own.
    pub id: u32,
    pub app_name: String,
    /// The app user model ID, which can also start the app.
    pub app_id: String,
    pub title: String,
    pub body: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Message {
    Posted(Notification),
    /// Dismissed on the PC, or taken back by its app, such as when a call stops ringing.
    Removed(u32),
    /// The privacy settings of Windows keep notifications from the helper.
    Denied,
}

impl Message {
    pub fn encode(&self) -> Vec<u8> {
        match self {
            Self::Posted(notification) => {
                let mut message = vec![VERSION, POSTED];
                message.extend(notification.id.to_le_bytes());
                let texts = [
                    &notification.app_name,
                    &notification.app_id,
                    &notification.title,
                    &notification.body,
                ];
                for (text, limit) in texts.into_iter().zip(LIMITS) {
                    let text = &text[..text.floor_char_boundary(limit)];
                    message.extend((text.len() as u16).to_le_bytes());
                    message.extend(text.as_bytes());
                }
                message
            }
            Self::Removed(id) => [&[VERSION, REMOVED][..], &id.to_le_bytes()].concat(),
            Self::Denied => vec![VERSION, DENIED],
        }
    }

    pub fn decode(message: &[u8]) -> Option<Self> {
        let (&[VERSION, kind], rest) = message.split_first_chunk()? else {
            return None;
        };
        if kind == DENIED {
            return rest.is_empty().then_some(Self::Denied);
        }
        let (id, mut rest) = rest.split_first_chunk()?;
        let id = u32::from_le_bytes(*id);
        if kind == REMOVED {
            return rest.is_empty().then_some(Self::Removed(id));
        }
        if kind != POSTED {
            return None;
        }
        let mut texts = [const { String::new() }; LIMITS.len()];
        for (text, limit) in texts.iter_mut().zip(LIMITS) {
            let (length, after) = rest.split_first_chunk()?;
            let length = usize::from(u16::from_le_bytes(*length));
            if length > limit {
                return None;
            }
            let (bytes, after) = after.split_at_checked(length)?;
            *text = str::from_utf8(bytes).ok()?.to_owned();
            rest = after;
        }
        let [app_name, app_id, title, body] = texts;
        rest.is_empty().then_some(Self::Posted(Notification {
            id,
            app_name,
            app_id,
            title,
            body,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn notification() -> Notification {
        Notification {
            id: 7,
            app_name: "Teams".into(),
            app_id: "MSTeams_8wekyb3d8bbwe!MSTeams".into(),
            title: "Zoë".into(),
            body: "Lunch?\nAt noon".into(),
        }
    }

    #[test]
    fn messages_survive_the_channel() {
        for message in [
            Message::Posted(notification()),
            Message::Posted(Notification::default()),
            Message::Removed(u32::MAX),
            Message::Denied,
        ] {
            assert_eq!(Message::decode(&message.encode()), Some(message));
        }
    }

    #[test]
    fn long_texts_are_cut_between_characters() {
        let long = Notification {
            app_name: "é".repeat(1000),
            app_id: "a".repeat(1000),
            title: format!("a{}", "é".repeat(1000)),
            body: "🙂".repeat(1000),
            ..notification()
        };
        let encoded = Message::Posted(long).encode();
        assert!(encoded.len() <= LARGEST);
        let Some(Message::Posted(cut)) = Message::decode(&encoded) else {
            panic!("a cut notification must still arrive");
        };
        assert_eq!(cut.title.len(), 511);
        assert_eq!(cut.body, "🙂".repeat(512));
    }

    #[test]
    fn anything_else_is_refused() {
        let good = Message::Posted(notification()).encode();
        for end in 0..good.len() {
            assert_eq!(Message::decode(&good[..end]), None, "{end}");
        }
        let mut longer = good.clone();
        longer.push(0);
        let mut other_version = good.clone();
        other_version[0] = 2;
        let mut unknown = good.clone();
        unknown[1] = 9;
        let mut not_text = good;
        not_text[8] = 0xFF;
        for message in [
            longer,
            other_version,
            unknown,
            not_text,
            vec![1, 2, 0],
            vec![1, 3, 0],
        ] {
            assert_eq!(Message::decode(&message), None, "{message:?}");
        }
    }

    #[test]
    fn a_text_over_its_limit_is_refused() {
        for (index, limit) in LIMITS.into_iter().enumerate() {
            for (length, is_good) in [(limit, true), (limit + 1, false)] {
                let mut message = vec![VERSION, POSTED, 7, 0, 0, 0];
                for text in 0..LIMITS.len() {
                    let length = if text == index { length } else { 0 };
                    message.extend((length as u16).to_le_bytes());
                    message.resize(message.len() + length, b'a');
                }
                assert_eq!(Message::decode(&message).is_some(), is_good, "{index}");
            }
        }
    }
}
