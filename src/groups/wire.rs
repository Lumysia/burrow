use std::collections::{BTreeMap, BTreeSet};

use iroh::EndpointId;
use p2panda_encryption::key_bundle::LongTermKeyBundle;
use serde::{Deserialize, Serialize};

use super::state::Group;
use super::{Entry, GroupId, Have, MAX_ENTRY, suite};
use crate::suite::derive;

pub const MAX_GROUP_MESSAGE: usize = MAX_ENTRY + 4096;
const RECENT: usize = 2;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum GroupWire {
    Have(Have),
    Entries(Vec<Entry>),
    Hello { group: GroupId, token: [u8; 32] },
    Prekey(Box<LongTermKeyBundle>),
}

impl GroupWire {
    pub fn group(&self) -> Option<GroupId> {
        match self {
            GroupWire::Have(have) => Some(have.group),
            GroupWire::Entries(entries) => {
                let group = entries.first()?.group();
                entries.iter().all(|entry| entry.group() == group).then_some(group)
            }
            GroupWire::Hello { group, .. } => Some(*group),
            GroupWire::Prekey(_) => None,
        }
    }

    pub fn batches(entries: Vec<Entry>) -> Vec<GroupWire> {
        crate::messages::batches_within(entries, MAX_ENTRY).into_iter().map(GroupWire::Entries).collect()
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Door {
    pub members: BTreeMap<EndpointId, BTreeSet<GroupId>>,
    pub tokens: BTreeMap<GroupId, Vec<[u8; 32]>>,
    pub addresses: BTreeMap<GroupId, Vec<[u8; 32]>>,
    pub prekey: Option<LongTermKeyBundle>,
}

impl Door {
    pub fn of<'a>(groups: impl IntoIterator<Item = &'a Group>, me: EndpointId, prekey: LongTermKeyBundle) -> Self {
        let mut door = Door { prekey: Some(prekey), ..Door::default() };
        for group in groups.into_iter().filter(|group| group.is_member()) {
            for device in group.devices().into_iter().filter(|device| *device != me) {
                door.members.entry(device).or_default().insert(group.id());
            }
            let recent = group.recent_secrets(RECENT);
            door.tokens.insert(group.id(), recent.iter().map(|secret| token_key(group.id(), secret)).collect());
            door.addresses.insert(group.id(), recent.iter().map(|secret| address_secret(group.id(), secret)).collect());
        }
        door
    }

    pub fn admits(&self, device: &EndpointId, group: &GroupId, token: &[u8; 32], binding: &[u8; 32]) -> bool {
        self.members.get(device).is_some_and(|groups| groups.contains(group))
            && self.tokens.get(group).is_some_and(|keys| keys.iter().any(|key| &token_for(key, binding) == token))
    }

    pub fn hello(&self, group: &GroupId, binding: &[u8; 32]) -> Option<GroupWire> {
        let key = self.tokens.get(group)?.first()?;
        Some(GroupWire::Hello { group: *group, token: token_for(key, binding) })
    }
}

fn token_key(group: GroupId, secret: &[u8; 32]) -> [u8; 32] {
    derive(suite(), "group member key", &[&group.0, secret])
}

fn token_for(key: &[u8; 32], binding: &[u8; 32]) -> [u8; 32] {
    derive(suite(), "group member", &[key, binding])
}

fn address_secret(group: GroupId, secret: &[u8; 32]) -> [u8; 32] {
    derive(suite(), "group address", &[&group.0, secret])
}
