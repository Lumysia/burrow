use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use super::{Circle, Stamp};
use crate::{Avatar, PersonId};

pub const MAX_SETTING: usize = 4096;
pub const MAX_SETTINGS: usize = 64;
pub const MAX_NICKNAME: usize = 128;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct FriendNote {
    stamp: Stamp,
    pub(crate) nickname: Option<String>,
    pub(crate) favorite: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct HeardProfile {
    stamp: Stamp,
    pub(crate) name: String,
    pub(crate) avatar: Avatar,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Notes {
    pub(crate) friends: BTreeMap<PersonId, FriendNote>,
    pub(crate) profiles: BTreeMap<PersonId, HeardProfile>,
    pub(crate) settings: BTreeMap<String, (Stamp, Option<String>)>,
}

fn newer<K: Ord + Clone, V: Clone>(mine: &mut BTreeMap<K, V>, offered: BTreeMap<K, V>, stamp: impl Fn(&V) -> Stamp, now: u64) -> bool {
    let mut changed = false;
    for (key, value) in offered {
        let at = stamp(&value);
        if at.at > now.saturating_add(crate::identity::SKEW) || mine.get(&key).is_some_and(|held| stamp(held) >= at) {
            continue;
        }
        mine.insert(key, value);
        changed = true;
    }
    changed
}

impl Circle {
    pub(crate) fn notes(&self) -> &Notes {
        &self.notes
    }

    pub(crate) fn note_friend(&mut self, person: PersonId, nickname: Option<String>, favorite: bool, now: u64) -> bool {
        let before = self.notes.friends.get(&person);
        if before.is_some_and(|n| n.nickname == nickname && n.favorite == favorite) {
            return false;
        }
        let stamp = Stamp::after(now, before.map(|n| n.stamp));
        self.notes.friends.insert(person, FriendNote { stamp, nickname, favorite });
        self.revision += 1;
        true
    }

    pub(crate) fn note_profile(&mut self, person: PersonId, name: String, avatar: Avatar, now: u64) -> bool {
        let before = self.notes.profiles.get(&person);
        if before.is_some_and(|p| p.name == name && p.avatar == avatar) {
            return false;
        }
        let stamp = Stamp::after(now, before.map(|p| p.stamp));
        self.notes.profiles.insert(person, HeardProfile { stamp, name, avatar });
        self.revision += 1;
        true
    }

    pub(crate) fn note_setting(&mut self, key: String, value: Option<String>, now: u64) -> bool {
        let before = self.notes.settings.get(&key);
        if before.is_some_and(|(_, v)| *v == value) {
            return false;
        }
        let stamp = Stamp::after(now, before.map(|(s, _)| *s));
        self.notes.settings.insert(key, (stamp, value));
        self.revision += 1;
        true
    }

    pub(crate) fn forget_notes(&mut self, person: &PersonId) {
        self.notes.profiles.remove(person);
        self.revision += 1;
    }

    pub(crate) fn merge_notes(&mut self, offered: Notes, now: u64) -> bool {
        let Notes { friends, profiles, settings } = offered;
        if settings.len() > MAX_SETTINGS || settings.iter().any(|(k, (_, v))| k.len() + v.as_ref().map_or(0, String::len) > MAX_SETTING) {
            return false;
        }
        let known: Vec<PersonId> = self.friends.keys().copied().collect();
        let profiles = profiles.into_iter().filter(|(p, _)| known.contains(p)).collect();
        let a = newer(&mut self.notes.friends, friends, |n| n.stamp, now);
        let b = newer(&mut self.notes.profiles, profiles, |p| p.stamp, now);
        let c = newer(&mut self.notes.settings, settings, |(s, _)| *s, now);
        if a || b || c {
            self.revision += 1;
        }
        a || b || c
    }
}
