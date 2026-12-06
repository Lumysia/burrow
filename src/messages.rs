use serde::{Deserialize, Serialize};

/// What friends say to each other, one message per stream. On the wire each kind has a number and a version
/// (`Envelope`), so a kind or version this build does not know is skipped, not fatal.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum Message {
    Request {
        name: String,
    },
    Accept {
        name: String,
    },
    Decline,
    Remove,
    Presence(Presence),
    /// How this player looks to friends: their name and avatar. Sent when they become friends and when either changes.
    Profile {
        name: String,
        avatar: Avatar,
    },
    /// Asks a friend for the picture with this hash (`picture_hash`), as their profile named it.
    PictureAsk {
        hash: Vec<u8>,
    },
    /// A picture a friend asked for. Check `picture_hash(bytes) == hash` before keeping it.
    Picture {
        hash: Vec<u8>,
        bytes: Vec<u8>,
    },
}

/// A player's avatar: one of the app's drawn animals, by name, or a picture of their own, by its hash (`picture_hash`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum Avatar {
    Animal { name: String },
    Picture { hash: Vec<u8> },
}

/// The largest picture a profile may carry. A square of about 128 points as JPEG or HEIC is a few kilobytes.
pub const MAX_PICTURE: usize = 64 * 1024;

/// The hash a profile names a picture by: BLAKE3, 32 bytes.
pub fn picture_hash(bytes: &[u8]) -> Vec<u8> {
    blake3::hash(bytes).as_bytes().to_vec()
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum Presence {
    Offline,
    Online,
    /// `room`: the link of a room of the game this player hosts, for friends to join without asking.
    Playing {
        title_id: u64,
        game: String,
        room: Option<String>,
    },
}

/// A picture and its hash, with room to spare.
pub(crate) const MAX_MESSAGE: usize = MAX_PICTURE + 1024;

/// A message on the wire: its kind, the version of that kind, and the body in that version's encoding.
#[derive(Serialize, Deserialize)]
struct Envelope {
    kind: u16,
    version: u16,
    body: Vec<u8>,
}

fn encoded<T: Serialize>(value: &T) -> Vec<u8> {
    postcard::to_stdvec(value).expect("a message encodes")
}

impl Message {
    pub(crate) fn encode(&self) -> Vec<u8> {
        let (kind, body) = match self {
            Message::Request { name } => (1, encoded(name)),
            Message::Accept { name } => (2, encoded(name)),
            Message::Decline => (3, Vec::new()),
            Message::Remove => (4, Vec::new()),
            Message::Presence(presence) => (5, encoded(presence)),
            Message::Profile { name, avatar } => (6, encoded(&(name, avatar))),
            Message::PictureAsk { hash } => (7, encoded(hash)),
            Message::Picture { hash, bytes } => (8, encoded(&(hash, bytes))),
        };
        encoded(&Envelope { kind, version: 1, body })
    }

    /// The message, None for anything malformed and for kinds and versions this build does not know.
    pub(crate) fn decode(bytes: &[u8]) -> Option<Self> {
        let Envelope { kind, version, body } = postcard::from_bytes(bytes).ok()?;
        if version != 1 {
            return None;
        }
        let body = body.as_slice();
        Some(match kind {
            1 => Message::Request { name: postcard::from_bytes(body).ok()? },
            2 => Message::Accept { name: postcard::from_bytes(body).ok()? },
            3 => Message::Decline,
            4 => Message::Remove,
            5 => Message::Presence(postcard::from_bytes(body).ok()?),
            6 => {
                let (name, avatar) = postcard::from_bytes(body).ok()?;
                Message::Profile { name, avatar }
            }
            7 => Message::PictureAsk { hash: postcard::from_bytes(body).ok()? },
            8 => {
                let (hash, bytes) = postcard::from_bytes(body).ok()?;
                Message::Picture { hash, bytes }
            }
            _ => return None,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profiles_and_pictures_go_through_postcard() {
        let picture = vec![7u8; MAX_PICTURE];
        for message in [
            Message::Profile { name: "Sunny Otter".into(), avatar: Avatar::Animal { name: "Otter".into() } },
            Message::Profile { name: "Ana".into(), avatar: Avatar::Picture { hash: picture_hash(&picture) } },
            Message::PictureAsk { hash: picture_hash(&picture) },
            Message::Picture { hash: picture_hash(&picture), bytes: picture.clone() },
        ] {
            let bytes = message.encode();
            assert!(bytes.len() <= MAX_MESSAGE, "the largest picture fits a message");
            assert_eq!(Message::decode(&bytes), Some(message));
        }
    }

    #[test]
    fn unknown_kinds_and_versions_are_skipped() {
        assert_eq!(Message::decode(&encoded(&Envelope { kind: 999, version: 1, body: vec![] })), None);
        assert_eq!(Message::decode(&encoded(&Envelope { kind: 3, version: 2, body: vec![] })), None);
        assert_eq!(Message::decode(&encoded(&Envelope { kind: 3, version: 1, body: vec![] })), Some(Message::Decline));
    }
}
