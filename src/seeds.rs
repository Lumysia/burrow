use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

use crate::{
    PersonId,
    records::PERIOD,
    suite::{SUITE_1, derive},
};

pub(crate) type BlobRef = ([u8; 32], u64);
pub(crate) type DropNotice = ([u8; 32], [u8; 16]);

pub const LOOK_BACK: u64 = 14;
pub const MAX_LIFE: u64 = LOOK_BACK * PERIOD;
const MAX_HELD: usize = 4096;
pub const ITEMS_PER_FRIEND: usize = 64;
pub const ITEM_BYTES_PER_FRIEND: u64 = 4 * 1024 * 1024;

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
    entry: Entry,
    expires: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Entry {
    pub(crate) id: [u8; 16],
    pub(crate) item: [u8; 32],
    pub(crate) item_size: u64,
    pub(crate) blobs: Vec<[u8; 32]>,
    pub(crate) blob_size: u64,
    pub(crate) served: Vec<[u8; 32]>,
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

    pub(crate) fn hold(&mut self, from: PersonId, tag: [u8; 32], entry: Entry, now: u64) -> Option<u64> {
        let policy = self.policy();
        let fits = entry.blob_size <= policy.per_friend && entry.item_size <= ITEM_BYTES_PER_FRIEND;
        if policy.per_friend == 0 || policy.life == 0 || !fits || self.held.iter().any(|h| h.entry.id == entry.id && h.from != from) {
            return None;
        }
        self.held.retain(|h| h.entry.id != entry.id);
        let (expires, id) = (now.saturating_add(policy.life), entry.id);
        self.held.push(Held { from, tag, entry, expires });
        loop {
            let theirs = self.held.iter().filter(|h| h.from == from);
            let (count, items, blobs) = theirs.fold((0usize, 0u64, 0u64), |(c, i, b), h| {
                (c + 1, i.saturating_add(h.entry.item_size), b.saturating_add(h.entry.blob_size))
            });
            if count <= ITEMS_PER_FRIEND && items <= ITEM_BYTES_PER_FRIEND && blobs <= policy.per_friend {
                break;
            }
            let Some(oldest) = self.held.iter().position(|h| h.from == from) else { break };
            self.held.remove(oldest);
        }
        while self.held.len() > MAX_HELD {
            let mut counts: BTreeMap<PersonId, usize> = BTreeMap::new();
            for held in &self.held {
                *counts.entry(held.from).or_default() += 1;
            }
            let Some((most, _)) = counts.into_iter().max_by_key(|(_, count)| *count) else { break };
            let Some(oldest) = self.held.iter().position(|h| h.from == most) else { break };
            self.held.remove(oldest);
        }
        self.held.iter().any(|h| h.entry.id == id).then_some(expires)
    }

    #[cfg(test)]
    pub(crate) fn matching(&self, tags: &[[u8; 32]], now: u64) -> Vec<[u8; 32]> {
        self.matching_entries(tags, now).into_iter().map(|e| e.item).collect()
    }

    pub(crate) fn fetched(&mut self, id: &[u8; 16], blob: [u8; 32]) {
        for entry in self.held.iter_mut().map(|held| &mut held.entry).filter(|e| &e.id == id) {
            if entry.blobs.contains(&blob) && !entry.served.contains(&blob) {
                entry.served.push(blob);
            }
        }
    }

    pub(crate) fn matching_entries(&self, tags: &[[u8; 32]], now: u64) -> Vec<Entry> {
        self.held.iter().filter(|h| h.expires > now && tags.contains(&h.tag)).map(|h| h.entry.clone()).collect()
    }

    pub(crate) fn dropped(&mut self, from: &PersonId, tag: &[u8; 32], ids: &[[u8; 16]]) {
        self.held.retain(|h| !(h.from == *from && h.tag == *tag && ids.contains(&h.entry.id)));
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
        self.held.iter().flat_map(|h| h.entry.blobs.iter().copied().chain(std::iter::once(h.entry.item))).collect()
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

    pub(crate) fn handed_to(&self, id: &[u8; 16], holder: &PersonId) -> Option<PersonId> {
        self.handed.get(id).filter(|handed| handed.holders.contains(holder)).map(|handed| handed.to)
    }

    pub(crate) fn unhanded(&mut self, id: &[u8; 16], holder: &PersonId) {
        if let Some(handed) = self.handed.get_mut(id) {
            handed.holders.remove(holder);
            if handed.holders.is_empty() {
                self.handed.remove(id);
            }
        }
    }

    pub(crate) fn held_by(&self, id: &[u8; 16], holder: &PersonId) -> bool {
        self.handed.get(id).is_some_and(|handed| handed.holders.contains(holder))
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
    use crate::Identity;

    fn entry(n: u32, item_size: u64, blob_size: u64) -> Entry {
        let mut id = [0u8; 16];
        id[..4].copy_from_slice(&n.to_be_bytes());
        let blobs = if blob_size > 0 { vec![[n as u8; 32]] } else { vec![] };
        Entry { id, item: blake3::hash(&id).into(), item_size, blobs, blob_size, served: Vec::new() }
    }

    #[test]
    fn holders_keep_within_their_policy_and_hand_out_by_tag() {
        let (a, b) = (Identity::generate().id(), Identity::generate().id());
        let mut seeds = Seeds::default();
        seeds.set_policy(SeedPolicy { per_friend: 2500, life: 100 });
        assert!(seeds.hold(a, [1; 32], entry(1, 10, 1000), 0).is_some());
        assert!(seeds.hold(a, [1; 32], entry(2, 10, 1000), 1).is_some());
        assert!(seeds.hold(a, [2; 32], entry(3, 10, 1000), 2).is_some());
        assert_eq!(seeds.matching(&[[1; 32]], 3), vec![entry(2, 0, 0).item], "the oldest from that friend went over the cap");
        assert!(seeds.hold(b, [1; 32], entry(4, 10, 3000), 3).is_none(), "one larger than the whole cap is not held");
        assert!(seeds.hold(b, [1; 32], entry(5, ITEM_BYTES_PER_FRIEND + 1, 0), 3).is_none());
        assert!(seeds.hold(a, [1; 32], entry(2, 10, 1000), 3).is_some(), "the same friend handing it again replaces it");
        assert_eq!(seeds.matching(&[[1; 32]], 3).len(), 1, "still held once");
        assert!(seeds.hold(b, [1; 32], entry(2, 10, 1000), 3).is_none(), "another friend cannot take it over");
        assert!(seeds.blobs_held().contains(&[3; 32]) && seeds.blobs_held().contains(&entry(3, 0, 0).item));

        seeds.dropped(&b, &[2; 32], &[entry(3, 0, 0).id]);
        assert_eq!(seeds.matching(&[[2; 32]], 3).len(), 1, "only the one who handed it can drop it");
        seeds.dropped(&a, &[2; 32], &[entry(3, 0, 0).id]);
        assert!(seeds.matching(&[[2; 32]], 3).is_empty());
        seeds.expire(200);
        assert!(seeds.matching(&[[1; 32]], 200).is_empty(), "expired");
    }

    #[test]
    fn one_friend_flooding_holds_keeps_to_its_own_share() {
        let (flooder, other) = (Identity::generate().id(), Identity::generate().id());
        let mut seeds = Seeds::default();
        assert!(seeds.hold(other, [9; 32], entry(0, 1000, 0), 0).is_some());
        for n in 1..=5000 {
            seeds.hold(flooder, [7; 32], entry(n, 1000, 0), n as u64);
        }
        assert_eq!(seeds.matching(&[[9; 32]], 1), vec![entry(0, 0, 0).item], "the other friend's hold survives");
        assert_eq!(seeds.matching(&[[7; 32]], 1).len(), ITEMS_PER_FRIEND);
        assert!(postcard::to_stdvec(&seeds).unwrap().len() < 16 * 1024, "the circle stays small");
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
