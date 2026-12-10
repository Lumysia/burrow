use serde::{Deserialize, Serialize};

use crate::{DeviceList, Letter, Rollover};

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
    Profile {
        name: String,
        picture: Option<Vec<u8>>,
        fields: std::collections::HashMap<String, String>,
    },
    PictureAsk {
        hash: Vec<u8>,
    },
    Picture {
        hash: Vec<u8>,
        bytes: Vec<u8>,
    },
    Moved {
        from: String,
        to: String,
    },
    Letter {
        id: Vec<u8>,
        sent: u64,
        body: Vec<u8>,
    },
    Direct {
        id: Vec<u8>,
        with: String,
        mine: bool,
        sent: u64,
        text: String,
        reply_to: Option<Vec<u8>>,
        attachments: Vec<crate::Attachment>,
    },
    Moment {
        id: Vec<u8>,
        with: String,
        mine: bool,
        notes: Vec<crate::node::MomentNote>,
    },
    Delivered {
        ids: Vec<Vec<u8>>,
    },
    Synced,
    Reached,
    ProfileOf {
        person: String,
        name: String,
        picture: Option<Vec<u8>>,
        fields: std::collections::HashMap<String, String>,
    },
    History {
        bytes: Vec<u8>,
    },
    Read {
        id: Vec<u8>,
        with: String,
        up_to: Vec<u8>,
    },
    Changed {
        id: Vec<u8>,
        with: String,
        mine: bool,
        sent: u64,
        on: Vec<u8>,
        text: Option<String>,
    },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Look {
    Plain { legacy: String },
    Picture { hash: Vec<u8> },
}

impl Look {
    pub(crate) fn of(picture: Option<Vec<u8>>) -> Self {
        picture.map_or(Look::Plain { legacy: String::new() }, |hash| Look::Picture { hash })
    }

    pub(crate) fn picture(&self) -> Option<Vec<u8>> {
        match self {
            Look::Picture { hash } => Some(hash.clone()),
            Look::Plain { .. } => None,
        }
    }
}

pub type Fields = std::collections::BTreeMap<String, String>;
pub const MAX_FIELDS: usize = 32;
pub const MAX_FIELD_KEY: usize = 64;
pub const MAX_FIELDS_BYTES: usize = 1024;

pub fn check_fields<'a>(fields: impl IntoIterator<Item = (&'a String, &'a String)>) -> Result<(), crate::Error> {
    let (mut count, mut bytes) = (0, 0);
    for (key, value) in fields {
        let named = key.len() <= MAX_FIELD_KEY && key.split_once('.').is_some_and(|(app, rest)| !app.is_empty() && !rest.is_empty());
        if !named {
            return Err(crate::Error::Refused(format!("a field key is <app>.<name>, at most {MAX_FIELD_KEY} bytes: {key}")));
        }
        (count, bytes) = (count + 1, bytes + key.len() + value.len());
    }
    if count > MAX_FIELDS || bytes > MAX_FIELDS_BYTES {
        return Err(crate::Error::Refused(format!("at most {MAX_FIELDS} fields and {MAX_FIELDS_BYTES} bytes in all")));
    }
    Ok(())
}

pub const MAX_PICTURE: usize = 64 * 1024;

pub fn picture_hash(bytes: &[u8]) -> Vec<u8> {
    blake3::hash(bytes).as_bytes().to_vec()
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum Presence {
    Offline,
    Online,
    Active { activity: Vec<u8>, room: Option<String> },
}

pub const MAX_ACTIVITY: usize = 1024;

impl Presence {
    pub fn check(&self) -> Result<(), crate::Error> {
        match self {
            Presence::Active { activity, room } if activity.len() + room.as_ref().map_or(0, String::len) > MAX_ACTIVITY => {
                Err(crate::Error::Refused(format!("an activity and its room are at most {MAX_ACTIVITY} bytes")))
            }
            _ => Ok(()),
        }
    }
}

pub(crate) const MAX_MESSAGE: usize = MAX_PICTURE + 1024;

#[derive(Serialize, Deserialize)]
struct Envelope {
    id: u64,
    kind: u16,
    version: u16,
    body: Vec<u8>,
}

fn encoded<T: Serialize>(value: &T) -> Vec<u8> {
    postcard::to_stdvec(value).expect("a message encodes")
}

pub(crate) enum Wire {
    Nothing,
    Message(Message),
    Request { name: String, ticket: [u8; 32], half: crate::circle::Keyed, recovery: Option<crate::RecoveryKey>, reply: [u8; 32] },
    Keys { finding: crate::circle::Keyed, half: crate::circle::Keyed, recovery: Option<crate::RecoveryKey> },
    Rejoin { name: String, half: crate::circle::Keyed, recovery: Option<crate::RecoveryKey>, proof: [u8; 32], reply: [u8; 32] },
    Letters(Vec<Letter>),
    LettersRead { device: iroh::EndpointId, up_to: u64 },
    Accept { name: String, finding: crate::circle::Keyed, half: crate::circle::Keyed, recovery: Option<crate::RecoveryKey> },
    Rollover(Box<(Rollover, DeviceList)>),
    Followed(crate::PersonId),
    Item(Box<crate::Item>),
    Hold { tag: [u8; 32], item: Box<crate::Item>, blobs: Vec<crate::seeds::BlobRef> },
    SeedWanted(Vec<[u8; 32]>),
    Seeded(Vec<crate::Item>),
    Drop(Vec<crate::seeds::DropNotice>),
    Push(Vec<crate::PushTarget>),
    Took(Vec<[u8; 16]>),
    Lists(Vec<DeviceList>),
    ListsWanted { after: u64 },
    Bonds(Box<crate::circle::Bonds>),
    Names(Vec<(iroh::EndpointId, crate::circle::Named)>),
    Colors(Vec<(iroh::EndpointId, crate::circle::Colored)>),
    ReceiveKey(Box<crate::receive::ReceiveKey>),
    Reach(Vec<(String, u32)>),
    BondsWanted(Vec<crate::PersonId>),
    Bonded(Vec<(crate::circle::Summary, DeviceList)>),
    Group(Box<crate::groups::GroupWire>),
    Pointers(Vec<crate::gossip::Pointer>),
    PointersWanted(Vec<[u8; 32]>),
    Mailboxes(Vec<crate::mailbox::Offer>),
    Notes(Box<crate::circle::notes::Notes>),
    Sent(Vec<([u8; 16], crate::circle::sent::SentMark)>),
    Seen(Vec<(iroh::EndpointId, u64)>),
    RoomAsk([u8; 32]),
    RoomAt([u8; 32], iroh::EndpointAddr),
    Holding(Vec<[u8; 16]>),
    Mail(Vec<crate::mail::MailEntry>),
}

pub(crate) fn batches<T: Serialize>(items: Vec<T>) -> Vec<Vec<T>> {
    batches_within(items, MAX_MESSAGE / 2)
}

pub(crate) fn batches_within<T: Serialize>(items: Vec<T>, budget: usize) -> Vec<Vec<T>> {
    let mut batches: Vec<Vec<T>> = Vec::new();
    let mut size = 0;
    for item in items {
        let len = postcard::to_stdvec(&item).map_or(MAX_MESSAGE, |bytes| bytes.len());
        if batches.is_empty() || size + len > budget {
            batches.push(Vec::new());
            size = 0;
        }
        size += len;
        batches.last_mut().expect("a batch").push(item);
    }
    batches
}

impl Wire {
    pub(crate) fn encode(&self) -> Option<Vec<u8>> {
        let (kind, body) = match self {
            Wire::Rollover(rollover) => (9, encoded(rollover.as_ref())),
            Wire::Followed(person) => (16, encoded(person)),
            Wire::Item(item) => (10, encoded(item.as_ref())),
            Wire::Hold { tag, item, blobs } => (17, encoded(&(tag, item.as_ref(), blobs))),
            Wire::SeedWanted(tags) => (18, encoded(tags)),
            Wire::Seeded(items) => (19, encoded(items)),
            Wire::Drop(drops) => (20, encoded(drops)),
            Wire::Push(targets) => (21, encoded(targets)),
            Wire::Took(ids) => (22, encoded(ids)),
            Wire::Request { name, ticket, half, recovery, reply } => (1, encoded(&(name, ticket, half, recovery, reply))),
            Wire::Keys { finding, half, recovery } => (13, encoded(&(finding, half, recovery))),
            Wire::Rejoin { name, half, recovery, proof, reply } => (26, encoded(&(name, half, recovery, proof, reply))),
            Wire::Letters(letters) => (14, encoded(letters)),
            Wire::LettersRead { device, up_to } => (15, encoded(&(device, up_to))),
            Wire::Accept { name, finding, half, recovery } => (2, encoded(&(name, finding, half, recovery))),
            Wire::Message(message) => return message.encode(),
            Wire::Nothing => return None,
            Wire::Lists(lists) => (11, encoded(lists)),
            Wire::ListsWanted { after } => (12, encoded(after)),
            Wire::Bonds(bonds) => (23, encoded(bonds.as_ref())),
            Wire::Names(names) => (30, encoded(names)),
            Wire::Colors(colors) => (31, encoded(colors)),
            Wire::ReceiveKey(key) => (33, encoded(key)),
            Wire::Reach(urls) => (34, encoded(urls)),
            Wire::BondsWanted(persons) => (24, encoded(persons)),
            Wire::Bonded(entries) => (25, encoded(entries)),
            Wire::Group(wire) => (27, encoded(wire.as_ref())),
            Wire::Pointers(pointers) => (28, encoded(pointers)),
            Wire::PointersWanted(signers) => (29, encoded(signers)),
            Wire::Mailboxes(offers) => (35, encoded(offers)),
            Wire::Notes(notes) => (36, encoded(notes.as_ref())),
            Wire::Sent(marks) => (38, encoded(marks)),
            Wire::Holding(ids) => (39, encoded(ids)),
            Wire::Mail(entries) => (41, encoded(entries)),
            Wire::Seen(marks) => (42, encoded(marks)),
            Wire::RoomAsk(ask) => (43, encoded(ask)),
            Wire::RoomAt(ask, host) => (44, encoded(&(ask, host))),
        };
        let version = if [15, 26].contains(&kind) {
            2
        } else if [23].contains(&kind) {
            3
        } else if [2, 13].contains(&kind) {
            4
        } else if kind == 1 {
            5
        } else {
            1
        };
        Some(encoded(&Envelope { id: u64::from_le_bytes(crate::suite::random()), kind, version, body }))
    }

    pub(crate) fn id(bytes: &[u8]) -> Option<u64> {
        crate::strict::<Envelope>(bytes).map(|envelope| envelope.id)
    }

    pub(crate) fn decode(bytes: &[u8]) -> Option<Self> {
        let Envelope { kind, version, body, .. } = crate::strict(bytes)?;
        if version == 5 && kind == 1 {
            let (name, ticket, half, recovery, reply) = crate::strict(&body)?;
            return Some(Wire::Request { name, ticket, half, recovery, reply });
        }
        if version == 4 && kind == 2 {
            let (name, finding, half, recovery) = crate::strict(&body)?;
            return Some(Wire::Accept { name, finding, half, recovery });
        }
        if version == 2 && kind == 26 {
            let (name, half, recovery, proof, reply) = crate::strict(&body)?;
            return Some(Wire::Rejoin { name, half, recovery, proof, reply });
        }
        if version == 1 && kind == 17 {
            let (tag, item, blobs): ([u8; 32], crate::Item, Vec<crate::seeds::BlobRef>) = crate::strict(&body)?;
            return Some(Wire::Hold { tag, item: Box::new(item), blobs });
        }
        if version == 1 && kind == 18 {
            return Some(Wire::SeedWanted(crate::strict(&body)?));
        }
        if version == 1 && kind == 19 {
            return Some(Wire::Seeded(crate::strict(&body)?));
        }
        if version == 1 && kind == 22 {
            return Some(Wire::Took(crate::strict(&body)?));
        }
        if version == 1 && kind == 21 {
            return Some(Wire::Push(crate::strict(&body)?));
        }
        if version == 1 && kind == 43 {
            return Some(Wire::RoomAsk(crate::strict(&body)?));
        }
        if version == 1 && kind == 44 {
            let (ask, host) = crate::strict(&body)?;
            return Some(Wire::RoomAt(ask, host));
        }
        if version == 1 && kind == 42 {
            return Some(Wire::Seen(crate::strict(&body)?));
        }
        if version == 1 && kind == 41 {
            return Some(Wire::Mail(crate::strict(&body)?));
        }
        if version == 1 && kind == 20 {
            return Some(Wire::Drop(crate::strict(&body)?));
        }
        if version == 1 && kind == 10 {
            return Some(Wire::Item(Box::new(crate::strict(&body)?)));
        }
        if version == 1 && kind == 16 {
            return Some(Wire::Followed(crate::strict(&body)?));
        }
        if version == 1 && kind == 14 {
            return Some(Wire::Letters(crate::strict(&body)?));
        }
        if version == 2 && kind == 15 {
            let (device, up_to) = crate::strict(&body)?;
            return Some(Wire::LettersRead { device, up_to });
        }
        if version == 4 && kind == 13 {
            let (finding, half, recovery) = crate::strict(&body)?;
            return Some(Wire::Keys { finding, half, recovery });
        }
        if version == 3 && kind == 23 {
            return Some(Wire::Bonds(Box::new(crate::strict(&body)?)));
        }
        if version == 1 && kind == 34 {
            return Some(Wire::Reach(crate::strict(&body)?));
        }
        if version == 1 && kind == 33 {
            return Some(Wire::ReceiveKey(Box::new(crate::strict(&body)?)));
        }
        if version == 1 && kind == 31 {
            return Some(Wire::Colors(crate::strict(&body)?));
        }
        if version == 1 && kind == 30 {
            return Some(Wire::Names(crate::strict(&body)?));
        }
        if version == 1 && kind == 24 {
            return Some(Wire::BondsWanted(crate::strict(&body)?));
        }
        if version == 1 && kind == 25 {
            return Some(Wire::Bonded(crate::strict(&body)?));
        }
        if version == 1 && kind == 28 {
            return Some(Wire::Pointers(crate::strict(&body)?));
        }
        if version == 1 && kind == 38 {
            return Some(Wire::Sent(crate::strict(&body)?));
        }
        if version == 1 && kind == 39 {
            return Some(Wire::Holding(crate::strict(&body)?));
        }
        if version == 1 && kind == 36 {
            return Some(Wire::Notes(Box::new(crate::strict(&body)?)));
        }
        if version == 1 && kind == 35 {
            return Some(Wire::Mailboxes(crate::strict(&body)?));
        }
        if version == 1 && kind == 29 {
            return Some(Wire::PointersWanted(crate::strict(&body)?));
        }
        if version == 1 && kind == 27 {
            return Some(Wire::Group(Box::new(crate::strict(&body)?)));
        }
        if version == 1 && kind == 11 {
            return Some(Wire::Lists(crate::strict(&body)?));
        }
        if version == 1 && kind == 12 {
            return Some(Wire::ListsWanted { after: crate::strict(&body)? });
        }
        if kind == 9 && version == 1 {
            return Some(Wire::Rollover(Box::new(crate::strict(&body)?)));
        }
        Message::decode(bytes).map(Wire::Message)
    }
}

impl Message {
    pub(crate) fn encode(&self) -> Option<Vec<u8>> {
        let (kind, body) = match self {
            Message::Request { .. }
            | Message::Accept { .. }
            | Message::Moved { .. }
            | Message::Letter { .. }
            | Message::Direct { .. }
            | Message::Moment { .. }
            | Message::Delivered { .. }
            | Message::Synced
            | Message::Reached
            | Message::ProfileOf { .. }
            | Message::Changed { .. }
            | Message::Read { .. } => {
                return None;
            }
            Message::Decline => (3, Vec::new()),
            Message::Remove => (4, Vec::new()),
            Message::Presence(presence) => (40, encoded(presence)),
            Message::Profile { name, picture, fields } => {
                (37, encoded(&(name, picture, fields.iter().map(|(k, v)| (k.clone(), v.clone())).collect::<Fields>())))
            }
            Message::PictureAsk { hash } => (7, encoded(hash)),
            Message::Picture { hash, bytes } => (8, encoded(&(hash, bytes))),
            Message::History { bytes } => (32, encoded(bytes)),
        };
        Some(encoded(&Envelope { id: u64::from_le_bytes(crate::suite::random()), kind, version: 1, body }))
    }

    pub(crate) fn decode(bytes: &[u8]) -> Option<Self> {
        let Envelope { kind, version, body, .. } = crate::strict(bytes)?;
        if version != 1 {
            return None;
        }
        let body = body.as_slice();
        Some(match kind {
            3 => Message::Decline,
            4 => Message::Remove,
            40 => {
                let presence: Presence = crate::strict(body)?;
                presence.check().ok()?;
                Message::Presence(presence)
            }
            6 => {
                let (name, look): (String, Look) = crate::strict(body)?;
                Message::Profile { name, picture: look.picture(), fields: Default::default() }
            }
            37 => {
                let (name, picture, fields): (String, Option<Vec<u8>>, Fields) = crate::strict(body)?;
                check_fields(&fields).ok()?;
                Message::Profile { name, picture, fields: fields.into_iter().collect() }
            }
            7 => Message::PictureAsk { hash: crate::strict(body)? },
            32 => Message::History { bytes: crate::strict(body)? },
            8 => {
                let (hash, bytes) = crate::strict(body)?;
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
            Message::Profile { name: "Sunny Otter".into(), picture: None, fields: [("app.animal".into(), "otter".into())].into() },
            Message::Profile { name: "Ana".into(), picture: Some(picture_hash(&picture)), fields: Default::default() },
            Message::PictureAsk { hash: picture_hash(&picture) },
            Message::Picture { hash: picture_hash(&picture), bytes: picture.clone() },
        ] {
            let bytes = message.encode().unwrap();
            assert!(bytes.len() <= MAX_MESSAGE, "the largest picture fits a message");
            assert_eq!(Message::decode(&bytes), Some(message));
        }
    }

    #[test]
    fn every_message_kind_comes_back_as_itself_through_the_wire() {
        for message in [Message::Decline, Message::Remove, Message::Presence(Presence::Online), Message::History { bytes: vec![1, 2, 3] }] {
            let bytes = Wire::Message(message.clone()).encode().unwrap();
            assert!(matches!(Wire::decode(&bytes), Some(Wire::Message(back)) if back == message), "{message:?}");
        }
    }

    #[test]
    fn an_activity_is_the_apps_bytes_within_a_limit() {
        let room = Some("a-room".to_string());
        let fits = Presence::Active { activity: vec![7; MAX_ACTIVITY - 6], room: room.clone() };
        let bytes = Message::Presence(fits.clone()).encode().unwrap();
        assert_eq!(Message::decode(&bytes), Some(Message::Presence(fits)));
        let over = Presence::Active { activity: vec![7; MAX_ACTIVITY - 5], room };
        assert!(over.check().is_err());
        assert_eq!(Message::decode(&Message::Presence(over).encode().unwrap()), None, "a peer's oversized activity is dropped");
    }

    #[test]
    fn unknown_kinds_and_versions_are_skipped() {
        assert_eq!(Message::decode(&encoded(&Envelope { id: 0, kind: 999, version: 1, body: vec![] })), None);
        assert_eq!(Message::decode(&encoded(&Envelope { id: 0, kind: 3, version: 2, body: vec![] })), None);
        assert_eq!(Message::decode(&encoded(&Envelope { id: 0, kind: 3, version: 1, body: vec![] })), Some(Message::Decline));
    }

    #[test]
    fn every_message_gets_its_own_id() {
        let message = Message::Presence(Presence::Online);
        let (a, b) = (message.encode().unwrap(), message.encode().unwrap());
        assert_ne!(Wire::id(&a), Wire::id(&b));
        assert_eq!(Message::decode(&a), Message::decode(&b));
    }
}
