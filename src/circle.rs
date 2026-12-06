use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::{DeviceList, DevicePublic, PersonId, Rollover, suite::CryptoError};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Friend {
    pub name: String,
    pub list: DeviceList,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Circle {
    friends: BTreeMap<PersonId, Friend>,
    moved: BTreeMap<PersonId, PersonId>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Seen {
    Stranger,
    Current,
    Updated,
    Stale,
}

impl Circle {
    pub fn to_bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(self).expect("encodes")
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CryptoError> {
        let circle: Circle = crate::strict(bytes).ok_or(CryptoError::Malformed)?;
        for (person, friend) in &circle.friends {
            friend.list.verify()?;
            if friend.list.person() != *person {
                return Err(CryptoError::Malformed);
            }
        }
        Ok(circle)
    }

    pub fn friends(&self) -> impl Iterator<Item = (&PersonId, &Friend)> {
        self.friends.iter()
    }

    pub fn friend(&self, person: &PersonId) -> Option<&Friend> {
        self.friends.get(person)
    }

    pub fn moved_to(&self, person: &PersonId) -> Option<PersonId> {
        self.moved.get(person).copied()
    }

    pub(crate) fn add(&mut self, name: String, list: DeviceList) {
        self.friends.insert(list.person(), Friend { name, list });
    }

    pub(crate) fn remove(&mut self, person: &PersonId) -> bool {
        self.friends.remove(person).is_some()
    }

    pub(crate) fn see(&mut self, list: &DeviceList, device: &DevicePublic, now: u64) -> Seen {
        let person = list.person();
        if self.moved.contains_key(&person) {
            return Seen::Stale;
        }
        let Some(friend) = self.friends.get_mut(&person) else {
            return Seen::Stranger;
        };
        if friend.list == *list {
            return Seen::Current;
        }
        if list.supersedes(&friend.list, now) {
            friend.list = list.clone();
            return Seen::Updated;
        }
        match friend.list.find(&device.endpoint) {
            Some(entry) if entry.device == *device => Seen::Current,
            _ => Seen::Stale,
        }
    }

    pub(crate) fn roll_over(&mut self, rollover: &Rollover, list: &DeviceList, now: u64) -> Result<PersonId, CryptoError> {
        let old = rollover.from();
        let friend = self.friends.get(&old).ok_or(CryptoError::Signature)?;
        rollover.follows(&friend.list, now)?;
        list.verify()?;
        if list.person() != rollover.to() || list.key() != rollover.new_key() {
            return Err(CryptoError::Signature);
        }
        let name = friend.name.clone();
        self.friends.remove(&old);
        self.moved.insert(old, rollover.to());
        self.add(name, list.clone());
        Ok(rollover.to())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Device, DeviceEntry, Identity};

    fn entry(device: &Device) -> DeviceEntry {
        DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }
    }

    #[test]
    fn a_newer_list_replaces_the_one_kept_and_an_older_one_does_not() {
        let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
        let both = identity.list(vec![entry(&phone), entry(&laptop)]);
        let mut circle = Circle::default();
        circle.add("Haru".into(), both.clone());
        let now = crate::mailbox::now();
        assert_eq!(circle.see(&both, &laptop.public(), now), Seen::Current);

        let phone_only = both.changed(&identity, |d| d.retain(|e| e.device.endpoint == phone.endpoint()));
        assert_eq!(circle.see(&phone_only, &phone.public(), now), Seen::Updated);
        let circle = Circle::from_bytes(&circle.to_bytes()).unwrap();
        let mut circle = circle;
        assert_eq!(circle.see(&both, &laptop.public(), now), Seen::Stale, "the removed laptop, after a restart");
        assert_eq!(circle.see(&both, &phone.public(), now), Seen::Current, "the phone with an old list");
    }

    #[test]
    fn a_list_from_far_ahead_or_off_the_chain_is_refused() {
        let (identity, phone) = (Identity::generate(), Device::generate());
        let first = identity.list(vec![entry(&phone)]);
        let second = first.changed(&identity, |_| {});
        let now = crate::mailbox::now();
        assert!(second.supersedes(&first, now));
        assert!(!second.supersedes(&first, now - 2 * crate::identity::SKEW), "issued in the future");
        let stray = identity.list(vec![entry(&phone)]).changed(&identity, |_| {});
        assert!(!stray.supersedes(&first, now), "version 2 that does not name version 1");
    }

    #[test]
    fn friends_follow_a_rollover_once() {
        let (old, new, phone) = (Identity::generate(), Identity::generate(), Device::generate());
        let list = old.list(vec![entry(&phone)]);
        let mut circle = Circle::default();
        circle.add("Haru".into(), list.clone());
        let now = crate::mailbox::now();
        let new_list = new.list(vec![entry(&phone)]);
        let rollover = old.roll_over(&new);
        assert_eq!(circle.roll_over(&rollover, &new_list, now), Ok(new.id()));
        assert_eq!(circle.friend(&new.id()).map(|f| f.name.as_str()), Some("Haru"));
        assert_eq!(circle.see(&list, &phone.public(), now), Seen::Stale, "the old key's lists are dead");

        let thief = Identity::generate();
        let hijack = old.roll_over(&thief);
        assert!(circle.roll_over(&hijack, &thief.list(vec![entry(&phone)]), now).is_err(), "the first rollover won");
    }
}
