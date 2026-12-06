use super::*;

const MAX_TOMBSTONES: usize = 4096;
const MAX_TICKETS: usize = 8;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub(crate) struct Stamp {
    at: u64,
    nonce: u64,
}

impl Stamp {
    pub(crate) fn after(now: u64, before: Option<Stamp>) -> Self {
        let at = before.map_or(now, |b| now.max(b.at.saturating_add(1)));
        Self { at, nonce: u64::from_le_bytes(crate::suite::random()) }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Summary {
    person: PersonId,
    stamp: Stamp,
    name: String,
    list: u64,
    pair: Keyed,
    finding: Option<Keyed>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Bonds {
    finding: Keyed,
    tickets: Vec<Ticket>,
    moved: Vec<(PersonId, PersonId)>,
    removed: Vec<(PersonId, Stamp)>,
    friends: Vec<Summary>,
}

fn summary(person: &PersonId, friend: &Friend) -> Summary {
    Summary {
        person: *person,
        stamp: friend.stamp,
        name: friend.name.clone(),
        list: friend.list.version(),
        pair: friend.pair,
        finding: friend.finding,
    }
}

impl Circle {
    pub(crate) fn revision(&self) -> u64 {
        self.revision
    }

    fn bonds(&self) -> Bonds {
        Bonds {
            finding: self.finding,
            tickets: self.tickets.clone(),
            moved: self.moved.iter().map(|(old, new)| (*old, *new)).collect(),
            removed: self.removed.iter().map(|(person, stamp)| (*person, *stamp)).collect(),
            friends: self.friends.iter().map(|(person, friend)| summary(person, friend)).collect(),
        }
    }

    pub(crate) fn bonds_in_parts(&self) -> Vec<Bonds> {
        let Bonds { finding, tickets, moved, removed, friends } = self.bonds();
        let budget = crate::messages::MAX_MESSAGE / 4;
        let (mut friends, mut moved, mut removed) = (
            crate::messages::batches_within(friends, budget).into_iter(),
            crate::messages::batches_within(moved, budget).into_iter(),
            crate::messages::batches_within(removed, budget).into_iter(),
        );
        let mut parts = vec![Bonds {
            finding,
            tickets,
            moved: moved.next().unwrap_or_default(),
            removed: removed.next().unwrap_or_default(),
            friends: friends.next().unwrap_or_default(),
        }];
        loop {
            let (m, r, f) = (moved.next(), removed.next(), friends.next());
            if m.is_none() && r.is_none() && f.is_none() {
                return parts;
            }
            parts.push(Bonds {
                finding,
                tickets: Vec::new(),
                moved: m.unwrap_or_default(),
                removed: r.unwrap_or_default(),
                friends: f.unwrap_or_default(),
            });
        }
    }

    pub(crate) fn bonded(&self, wanted: &[PersonId]) -> Vec<(Summary, DeviceList)> {
        wanted.iter().filter_map(|person| self.friends.get(person).map(|f| (summary(person, f), f.list.clone()))).collect()
    }

    pub(crate) fn merge_bonds(&mut self, bonds: Bonds, now: u64) -> Vec<PersonId> {
        let mut changed = false;
        self.synced = now;
        let ahead = |stamp: &Stamp| stamp.at > now.saturating_add(crate::identity::SKEW);
        if bonds.finding.lists <= self.own && bonds.finding > self.finding {
            self.finding = bonds.finding;
            changed = true;
        }
        for ticket in bonds.tickets {
            if ticket.expires > now && !self.tickets.iter().any(|t| t.secret == ticket.secret) {
                self.tickets.push(ticket);
                changed = true;
            }
        }
        self.tickets.retain(|t| t.expires > now);
        self.tickets.sort_by_key(|t| std::cmp::Reverse(t.expires));
        self.tickets.truncate(MAX_TICKETS);
        for (person, stamp) in bonds.removed.into_iter().filter(|(_, stamp)| !ahead(stamp)) {
            changed |= self.take_tombstone(person, stamp);
        }
        for (old, new) in bonds.moved {
            if let std::collections::btree_map::Entry::Vacant(entry) = self.moved.entry(old) {
                entry.insert(new);
                changed = true;
            }
        }
        let mut wanted = Vec::new();
        let own = self.own;
        for summary in bonds.friends {
            if self.buried(&summary) || ahead(&summary.stamp) {
                continue;
            }
            match self.friends.get_mut(&summary.person) {
                Some(friend) => {
                    if summary.list > friend.list.version() {
                        wanted.push(summary.person);
                    }
                    changed |= take_summary(friend, &summary, own);
                }
                None => wanted.push(summary.person),
            }
        }
        changed |= self.settle_moves();
        self.keep_tombstones();
        if changed {
            self.revision += 1;
        }
        wanted
    }

    pub(crate) fn merge_bonded(&mut self, entries: Vec<(Summary, DeviceList)>, now: u64) {
        let mut changed = false;
        let own = self.own;
        for (summary, list) in entries {
            if list.person() != summary.person
                || list.verify().is_err()
                || list.issued() > now.saturating_add(crate::identity::SKEW)
                || self.buried(&summary)
                || summary.stamp.at > now.saturating_add(crate::identity::SKEW)
            {
                continue;
            }
            match self.friends.get_mut(&summary.person) {
                Some(friend) => {
                    if list.version() > friend.list.version() {
                        friend.list = list;
                        changed = true;
                    }
                    changed |= take_summary(friend, &summary, own);
                }
                None => {
                    let bound = own.saturating_add(list.version());
                    let pair = if summary.pair.lists <= bound { summary.pair } else { Keyed::first(bound, crate::suite::random()) };
                    let finding = summary.finding.filter(|f| f.lists <= list.version());
                    let friend = Friend::new(summary.name.clone(), list, finding, pair, summary.stamp);
                    self.friends.insert(summary.person, friend);
                    changed = true;
                }
            }
        }
        changed |= self.settle_moves();
        if changed {
            self.revision += 1;
        }
    }

    pub(super) fn keep_tombstones(&mut self) {
        while self.removed.len() > MAX_TOMBSTONES {
            let Some(oldest) = self.removed.iter().min_by_key(|(_, stamp)| **stamp).map(|(person, _)| *person) else { break };
            self.removed.remove(&oldest);
        }
    }

    fn buried(&self, summary: &Summary) -> bool {
        self.moved.contains_key(&summary.person) || self.removed.get(&summary.person).is_some_and(|stamp| *stamp >= summary.stamp)
    }

    fn take_tombstone(&mut self, person: PersonId, stamp: Stamp) -> bool {
        if self.removed.get(&person).is_some_and(|known| *known >= stamp) {
            return false;
        }
        self.removed.insert(person, stamp);
        if self.friends.get(&person).is_some_and(|f| f.stamp < stamp) {
            self.forget(&person);
        }
        true
    }

    fn settle_moves(&mut self) -> bool {
        let settled: Vec<PersonId> = self
            .moved
            .iter()
            .filter(|(old, new)| self.friends.contains_key(old) && self.friends.contains_key(new))
            .map(|(old, _)| *old)
            .collect();
        for old in &settled {
            self.friends.remove(old);
        }
        !settled.is_empty()
    }
}

fn take_summary(friend: &mut Friend, summary: &Summary, own: u64) -> bool {
    let mut changed = false;
    if summary.stamp > friend.stamp {
        friend.stamp = summary.stamp;
        friend.name = summary.name.clone();
        changed = true;
    }
    if summary.pair.lists <= own.saturating_add(friend.list.version()) && summary.pair > friend.pair {
        friend.pair = summary.pair;
        changed = true;
    }
    if summary.finding.is_none_or(|f| f.lists <= friend.list.version()) && summary.finding > friend.finding {
        friend.finding = summary.finding;
        changed = true;
    }
    changed
}
