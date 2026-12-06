use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

use crate::{
    Item, PersonId,
    records::PERIOD,
    suite::{SUITE_1, derive},
};

pub(crate) type BlobRef = ([u8; 32], u64);
pub(crate) type DropNotice = ([u8; 32], [u8; 16]);

pub const LOOK_BACK: u64 = 14;
pub const MAX_LIFE: u64 = LOOK_BACK * PERIOD;
const MAX_HELD: usize = 4096;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct SeedPolicy {
    pub per_friend: u64,
    pub life: u64,
}

impl Default for SeedPolicy {
    fn default() -> Self {
        Self { per_friend: 256 * 1024 * 1024, life: 7 * PERIOD }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Held {
    from: PersonId,
    tag: [u8; 32],
    item: Item,
    blobs: Vec<[u8; 32]>,
    size: u64,
    expires: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Handed {
    tag: [u8; 32],
    to: PersonId,
    at: u64,
    holders: BTreeSet<PersonId>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Seeds {
    policy: Option<SeedPolicy>,
    held: Vec<Held>,
    asked: BTreeMap<PersonId, u64>,
    handed: BTreeMap<[u8; 16], Handed>,
    drops: BTreeMap<PersonId, Vec<DropNotice>>,
}

pub(crate) fn tag(pair: &[u8; 32], day: u64) -> [u8; 32] {
    derive(SUITE_1, "seed tag", &[pair, &day.to_be_bytes()])
}

impl Seeds {
    pub(crate) fn policy(&self) -> SeedPolicy {
        self.policy.unwrap_or_default()
    }

    pub(crate) fn set_policy(&mut self, policy: SeedPolicy) {
        self.policy = Some(SeedPolicy { life: policy.life.min(MAX_LIFE), ..policy });
    }

    pub(crate) fn hold(&mut self, from: PersonId, tag: [u8; 32], item: Item, blobs: Vec<[u8; 32]>, size: u64, now: u64) -> Option<u64> {
        let policy = self.policy();
        if policy.per_friend == 0 || policy.life == 0 || size > policy.per_friend || self.held.iter().any(|h| h.item.id == item.id) {
            return None;
        }
        let expires = now.saturating_add(policy.life);
        self.held.push(Held { from, tag, item, blobs, size, expires });
        let mut used: u64 = self.held.iter().filter(|h| h.from == from).map(|h| h.size).sum();
        while used > policy.per_friend {
            let Some(oldest) = self.held.iter().position(|h| h.from == from) else { break };
            used -= self.held.remove(oldest).size;
        }
        if self.held.len() > MAX_HELD {
            self.held.remove(0);
        }
        Some(expires)
    }

    pub(crate) fn matching(&self, tags: &[[u8; 32]], now: u64) -> Vec<Item> {
        self.held.iter().filter(|h| h.expires > now && tags.contains(&h.tag)).map(|h| h.item.clone()).collect()
    }

    pub(crate) fn dropped(&mut self, from: &PersonId, tag: &[u8; 32], ids: &[[u8; 16]]) {
        self.held.retain(|h| !(h.from == *from && h.tag == *tag && ids.contains(&h.item.id)));
    }

    pub(crate) fn expire(&mut self, now: u64) {
        self.held.retain(|h| h.expires > now);
        self.handed.retain(|_, h| h.at.saturating_add(MAX_LIFE) > now);
    }

    pub(crate) fn forget_friend(&mut self, person: &PersonId) {
        self.held.retain(|h| h.from != *person);
        self.asked.remove(person);
        self.drops.remove(person);
        self.handed.retain(|_, h| h.to != *person);
        for handed in self.handed.values_mut() {
            handed.holders.remove(person);
        }
    }

    pub(crate) fn blobs_held(&self) -> BTreeSet<[u8; 32]> {
        self.held.iter().flat_map(|h| h.blobs.iter().copied()).collect()
    }

    pub(crate) fn days_to_ask(&self, holder: &PersonId, today: u64) -> std::ops::RangeInclusive<u64> {
        let first = today.saturating_sub(LOOK_BACK - 1);
        let from = self.asked.get(holder).map_or(first, |day| day.saturating_sub(1).max(first));
        from..=today
    }

    pub(crate) fn asked(&mut self, holder: PersonId, today: u64) {
        self.asked.insert(holder, today);
    }

    pub(crate) fn handed(&mut self, id: [u8; 16], tag: [u8; 32], to: PersonId, holder: PersonId, now: u64) {
        self.handed.entry(id).or_insert_with(|| Handed { tag, to, at: now, holders: BTreeSet::new() }).holders.insert(holder);
    }

    pub(crate) fn delivered(&mut self, id: &[u8; 16]) {
        if let Some(handed) = self.handed.remove(id) {
            for holder in handed.holders {
                self.drops.entry(holder).or_default().push((handed.tag, *id));
            }
        }
    }

    pub(crate) fn drops_for(&self, holder: &PersonId) -> Vec<DropNotice> {
        self.drops.get(holder).cloned().unwrap_or_default()
    }

    pub(crate) fn drops_sent(&mut self, holder: &PersonId) {
        self.drops.remove(holder);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Device, Draft, Identity};

    fn item(size: usize) -> Item {
        let (person, device) = (Identity::generate(), Device::generate());
        let draft = Draft { from: person.id(), to: person.id(), sent: 0, kind: 1, content: &vec![0; size] };
        Item::seal(&device, draft, &[device.public()]).unwrap()
    }

    #[test]
    fn holders_keep_within_their_policy_and_hand_out_by_tag() {
        let (a, b) = (Identity::generate().id(), Identity::generate().id());
        let mut seeds = Seeds::default();
        seeds.set_policy(SeedPolicy { per_friend: 2500, life: 100 });
        let (one, two, three) = (item(10), item(10), item(10));
        assert!(seeds.hold(a, [1; 32], one.clone(), vec![], 1000, 0).is_some());
        assert!(seeds.hold(a, [1; 32], two.clone(), vec![], 1000, 1).is_some());
        assert!(seeds.hold(a, [2; 32], three.clone(), vec![[9; 32]], 1000, 2).is_some());
        assert_eq!(seeds.matching(&[[1; 32]], 3), vec![two.clone()], "the oldest from that friend went over the cap");
        assert!(seeds.hold(b, [1; 32], item(10), vec![], 3000, 3).is_none(), "one larger than the whole cap is not held");
        assert!(seeds.hold(a, [1; 32], two.clone(), vec![], 1000, 3).is_none(), "nor twice");
        assert_eq!(seeds.blobs_held(), BTreeSet::from([[9; 32]]));

        seeds.dropped(&b, &[2; 32], &[three.id]);
        assert_eq!(seeds.matching(&[[2; 32]], 3).len(), 1, "only the one who handed it can drop it");
        seeds.dropped(&a, &[2; 32], &[three.id]);
        assert!(seeds.matching(&[[2; 32]], 3).is_empty());
        seeds.expire(200);
        assert!(seeds.matching(&[[1; 32]], 200).is_empty(), "expired");
    }

    #[test]
    fn askers_look_back_from_where_they_last_asked() {
        let holder = Identity::generate().id();
        let mut seeds = Seeds::default();
        assert_eq!(seeds.days_to_ask(&holder, 100), (100 - LOOK_BACK + 1)..=100);
        seeds.asked(holder, 100);
        assert_eq!(seeds.days_to_ask(&holder, 102), 99..=102);
        assert_ne!(tag(&[1; 32], 5), tag(&[1; 32], 6));
    }

    #[test]
    fn a_delivered_item_owes_a_drop_to_each_holder() {
        let (x, f, g) = (Identity::generate().id(), Identity::generate().id(), Identity::generate().id());
        let mut seeds = Seeds::default();
        seeds.handed([7; 16], [3; 32], x, f, 0);
        seeds.handed([7; 16], [3; 32], x, g, 0);
        seeds.delivered(&[7; 16]);
        assert_eq!(seeds.drops_for(&f), vec![([3; 32], [7; 16])]);
        assert_eq!(seeds.drops_for(&g), vec![([3; 32], [7; 16])]);
        seeds.drops_sent(&f);
        assert!(seeds.drops_for(&f).is_empty());
    }
}
