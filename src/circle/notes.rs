use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use super::{Circle, Stamp};
use crate::{Fields, PersonId};

pub const MAX_SETTING: usize = 4096;
pub const MAX_SETTINGS: usize = 64;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct HeardProfile {
    stamp: Stamp,
    pub(crate) name: String,
    pub(crate) picture: Option<Vec<u8>>,
    pub(crate) fields: Fields,
}

type Entry = (Stamp, Option<String>);

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Notes {
    pub(crate) friends: BTreeMap<(PersonId, String), Entry>,
    pub(crate) profiles: BTreeMap<PersonId, HeardProfile>,
    pub(crate) settings: BTreeMap<String, Entry>,
    pub(crate) fields: Option<(Stamp, Fields)>,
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

    pub(crate) fn note_friend(&mut self, person: PersonId, key: String, value: Option<String>, now: u64) -> bool {
        let key = (person, key);
        let before = self.notes.friends.get(&key);
        if before.is_some_and(|(_, v)| *v == value) {
            return false;
        }
        let stamp = Stamp::after(now, before.map(|(s, _)| *s));
        self.notes.friends.insert(key, (stamp, value));
        self.revision += 1;
        true
    }

    pub(crate) fn note_fields(&mut self, fields: Fields, now: u64) -> bool {
        let before = self.notes.fields.as_ref();
        if before.is_some_and(|(_, f)| *f == fields) {
            return false;
        }
        self.notes.fields = Some((Stamp::after(now, before.map(|(s, _)| *s)), fields));
        self.revision += 1;
        true
    }

    pub(crate) fn note_profile(&mut self, person: PersonId, name: String, picture: Option<Vec<u8>>, fields: Fields, now: u64) -> bool {
        let before = self.notes.profiles.get(&person);
        if before.is_some_and(|p| p.name == name && p.picture == picture && p.fields == fields) {
            return false;
        }
        let stamp = Stamp::after(now, before.map(|p| p.stamp));
        self.notes.profiles.insert(person, HeardProfile { stamp, name, picture, fields });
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
        self.notes.friends.retain(|(p, _), _| p != person);
        self.revision += 1;
    }

    pub(crate) fn merge_notes(&mut self, offered: Notes, now: u64) -> bool {
        let Notes { friends, profiles, settings, fields } = offered;
        let fits = |(k, (_, v)): (&String, &Entry)| k.len() + v.as_ref().map_or(0, String::len) <= MAX_SETTING;
        if settings.len() > MAX_SETTINGS || !settings.iter().all(fits) || !friends.iter().all(|((_, k), e)| fits((k, e))) {
            return false;
        }
        if fields.as_ref().is_some_and(|(_, f)| crate::check_fields(f).is_err()) {
            return false;
        }
        let own_fields = match (fields, &self.notes.fields) {
            (Some(offered), Some(held)) if offered.0 <= held.0 || offered.0.at > now.saturating_add(crate::identity::SKEW) => false,
            (Some(offered), _) if offered.0.at <= now.saturating_add(crate::identity::SKEW) => {
                self.notes.fields = Some(offered);
                true
            }
            _ => false,
        };
        let known: Vec<PersonId> = self.friends.keys().copied().collect();
        let profiles = profiles.into_iter().filter(|(p, _)| known.contains(p)).collect();
        let friends = friends.into_iter().filter(|((p, _), _)| known.contains(p)).collect();
        let a = newer(&mut self.notes.friends, friends, |(s, _)| *s, now) | own_fields;
        let b = newer(&mut self.notes.profiles, profiles, |p| p.stamp, now);
        let c = newer(&mut self.notes.settings, settings, |(s, _)| *s, now);
        if a || b || c {
            self.revision += 1;
        }
        a || b || c
    }
}
