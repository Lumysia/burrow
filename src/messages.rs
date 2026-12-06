use serde::{Deserialize, Serialize};

pub const FRIENDS_ALPN: &[u8] = b"nx2a-online/friends/1";

/// What friends say to each other, one message per stream.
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

/// A picture and its hash, with room to spare. 0.1.0 read at most 4096 bytes, so it drops a picture it is sent, and every
/// message kind added since: it reads none of them.
pub(crate) const MAX_MESSAGE: usize = MAX_PICTURE + 1024;

impl Message {
    pub(crate) fn encode(&self) -> Vec<u8> {
        postcard::to_stdvec(self).expect("a message encodes")
    }

    pub(crate) fn decode(bytes: &[u8]) -> Option<Self> {
        postcard::from_bytes(bytes).ok()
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
    fn the_messages_of_0_1_0_keep_their_encoding() {
        // 0.1.0 clients read these: their variant numbers must not move
        assert_eq!(Message::Decline.encode(), vec![2]);
        assert_eq!(Message::Presence(Presence::Online).encode(), vec![4, 1]);
    }

    #[test]
    fn a_picture_is_named_by_its_blake3_hash() {
        assert_eq!(picture_hash(b"abc"), blake3::hash(b"abc").as_bytes().to_vec());
        assert_eq!(picture_hash(b"abc").len(), 32);
    }
}
