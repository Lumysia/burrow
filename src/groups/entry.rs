use iroh::EndpointId;
use p2panda_encryption::data_scheme::{DirectMessage, GroupSecretId};
use p2panda_encryption::key_bundle::LongTermKeyBundle;
use serde::{Deserialize, Serialize};

use super::keys::Dgm;
use super::{DataId, DeviceId, GroupId, MAX_ENTRY, OpId, Role};
use crate::attachments::Attachment;
use crate::identity::{Device, DeviceList, PersonId, Rollover};
use crate::suite::{CryptoError, Tagged, VerifyingKey};

const ENTRY: &str = "group entry";
pub(crate) const VERSION: u16 = 1;

pub(crate) type Direct = DirectMessage<DeviceId, OpId, Dgm>;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub(crate) body: Body,
    signature: Tagged,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Body {
    pub version: u16,
    pub group: GroupId,
    pub author: PersonId,
    pub device: EndpointId,
    pub sent: u64,
    pub deps: Vec<OpId>,
    pub content: Content,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Content {
    Op(Box<Op>),
    Data(Data),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Op {
    pub seq: u64,
    pub change: Change,
    pub secret: Option<GroupSecretId>,
    pub shared: Vec<GroupSecretId>,
    pub direct: Vec<Direct>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Data {
    pub number: u64,
    pub after: u64,
    pub secret: GroupSecretId,
    pub nonce: [u8; 24],
    pub ciphertext: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Change {
    Create { nonce: [u8; 16], members: Vec<(Person, Role)> },
    Add { person: Person, role: Role },
    Remove { person: PersonId, seen: Vec<(DeviceId, u64)> },
    Role { person: PersonId, role: Role, seen: Vec<(DeviceId, u64)> },
    Devices { person: Person },
    Moved { seat: PersonId, chain: Vec<(Rollover, DeviceList)>, person: Person },
    Prekey { bundle: LongTermKeyBundle },
    Rotate,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Person {
    pub list: DeviceList,
    pub bundles: Vec<(EndpointId, LongTermKeyBundle)>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Payload {
    Info { name: String },
    Message { text: String, reply_to: Option<DataId>, attachments: Vec<Attachment> },
    Post { text: String, attachments: Vec<Attachment> },
    Comment { on: DataId, text: String },
    Like { on: DataId },
    Unlike { on: DataId },
    Delete { on: DataId },
    Retract { on: DataId },
    Edit { on: DataId, text: String },
    Read { up_to: DataId },
}

impl Entry {
    pub(crate) fn sign(device: &Device, body: Body) -> Self {
        let signature = device.sign(ENTRY, &postcard::to_stdvec(&body).expect("encodes"));
        Self { body, signature }
    }

    pub(crate) fn verify(&self, key: &VerifyingKey) -> Result<(), CryptoError> {
        key.verify(ENTRY, &postcard::to_stdvec(&self.body).expect("encodes"), &self.signature)
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(self).expect("encodes")
    }

    pub fn from_bytes(bytes: &[u8]) -> Option<Self> {
        if bytes.len() > MAX_ENTRY {
            return None;
        }
        let entry: Self = crate::strict(bytes)?;
        (entry.body.version == VERSION).then_some(entry)
    }

    pub fn group(&self) -> GroupId {
        self.body.group
    }

    pub fn author(&self) -> PersonId {
        self.body.author
    }

    pub fn device(&self) -> EndpointId {
        self.body.device
    }

    pub fn sent(&self) -> u64 {
        self.body.sent
    }

    pub fn content(&self) -> &Content {
        &self.body.content
    }

    pub(crate) fn op_id(&self) -> Option<OpId> {
        match &self.body.content {
            Content::Op(op) => Some(OpId { device: self.body.device.into(), seq: op.seq }),
            Content::Data(_) => None,
        }
    }

    pub(crate) fn data_id(&self) -> Option<DataId> {
        match &self.body.content {
            Content::Data(data) => Some(DataId { device: self.body.device.into(), number: data.number }),
            Content::Op(_) => None,
        }
    }

    pub(crate) fn op(&self) -> Option<&Op> {
        match &self.body.content {
            Content::Op(op) => Some(op),
            Content::Data(_) => None,
        }
    }
}
