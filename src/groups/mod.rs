mod core;
mod data;
mod entry;
mod keys;
mod seats;
mod state;
mod sync;
#[cfg(test)]
mod tests;
mod wire;

use std::fmt;

use iroh::EndpointId;
use p2panda_auth::Access;
use p2panda_auth::traits::Conditions;
use serde::{Deserialize, Serialize};

use crate::identity::PersonId;
use crate::suite::{Digest, SUITE_1};

pub use entry::{Change, Content, Entry, Payload, Person};
pub use keys::GroupKeys;
pub use seats::MAX_CHAIN;
pub use state::{Event, Group, GroupError, Member};
pub use sync::Have;
pub use wire::{Door, GroupWire, MAX_GROUP_MESSAGE};

pub type Bundle = p2panda_encryption::key_bundle::LongTermKeyBundle;

pub fn bundle_fits(bundle: &Bundle, device: &crate::identity::DevicePublic) -> bool {
    use p2panda_encryption::traits::KeyBundle;
    bundle.identity_key() == &keys::identity_key(device) && bundle.verify().is_ok()
}

pub const MAX_PEOPLE: usize = 64;
pub const MAX_ENTRY: usize = 1024 * 1024;
pub const MAX_PAYLOAD: usize = 48 * 1024;
pub const ROTATE_AFTER: u64 = 24 * 60 * 60;
pub const KEEP: u64 = 30 * 24 * 60 * 60;

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct GroupId(pub [u8; 32]);

impl GroupId {
    pub fn generate() -> Self {
        Self(crate::suite::random())
    }

    pub fn to_text(&self) -> String {
        data_encoding::BASE32_NOPAD.encode(&self.0).to_lowercase()
    }

    pub fn from_text(text: &str) -> Option<Self> {
        let bytes = data_encoding::BASE32_NOPAD.decode(text.to_uppercase().as_bytes()).ok()?;
        Some(Self(bytes.try_into().ok()?))
    }
}

impl fmt::Debug for GroupId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "GroupId({})", &self.to_text()[..8])
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub(crate) struct Actor(Digest);

impl Actor {
    fn person(person: PersonId) -> Self {
        Self(person.0)
    }

    fn group(group: GroupId) -> Self {
        Self(Digest { suite: 0, bytes: group.0 })
    }

    fn to_person(self) -> PersonId {
        PersonId(self.0)
    }
}

impl fmt::Display for Actor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&data_encoding::HEXLOWER.encode(&self.0.bytes[..4]))
    }
}

impl fmt::Debug for Actor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

impl p2panda_auth::core::Author for Actor {}

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct DeviceId(pub [u8; 32]);

impl From<EndpointId> for DeviceId {
    fn from(endpoint: EndpointId) -> Self {
        Self(*endpoint.as_bytes())
    }
}

impl fmt::Debug for DeviceId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&data_encoding::HEXLOWER.encode(&self.0[..4]))
    }
}

impl p2panda_encryption::traits::IdentityHandle for DeviceId {}

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct OpId {
    pub device: DeviceId,
    pub seq: u64,
}

impl fmt::Display for OpId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?}/{}", self.device, self.seq)
    }
}

impl fmt::Debug for OpId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

impl p2panda_auth::core::OperationId for OpId {}
impl p2panda_encryption::traits::OperationId for OpId {}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct DataId {
    pub device: DeviceId,
    pub number: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize, uniffi::Enum)]
pub enum Role {
    Reader,
    Member,
    Inviter,
    Admin,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Serialize, Deserialize)]
pub(crate) struct MayAdd;

impl Conditions for MayAdd {
    fn may_add(&self) -> bool {
        true
    }
}

impl Role {
    fn access(self) -> Access<MayAdd> {
        match self {
            Role::Reader => Access::read(),
            Role::Member => Access::write(),
            Role::Inviter => Access::write().with_conditions(MayAdd),
            Role::Admin => Access::manage(),
        }
    }

    fn of(access: &Access<MayAdd>) -> Option<Self> {
        if access.is_manage() {
            Some(Role::Admin)
        } else if access.is_write() {
            Some(if access.conditions.is_some() { Role::Inviter } else { Role::Member })
        } else if access.is_read() {
            Some(Role::Reader)
        } else {
            None
        }
    }

    pub fn may_post(self) -> bool {
        self >= Role::Member
    }

    pub fn may_add(self) -> bool {
        self >= Role::Inviter
    }

    pub fn may_manage(self) -> bool {
        self == Role::Admin
    }
}

pub(crate) fn suite() -> u16 {
    SUITE_1
}
