use super::*;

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
    mine: Keyed,
    theirs: Option<Keyed>,
    finding: Option<Keyed>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Bonds {
    finding: Keyed,
    tickets: Vec<Ticket>,
    rollovers: Vec<(Rollover, DeviceList, Vec<PersonId>)>,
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
        mine: friend.mine,
        theirs: friend.theirs,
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
            rollovers: self.rollovers.iter().map(|p| (p.statement.clone(), p.list.clone(), p.followed.iter().copied().collect())).collect(),
            moved: self.moved.iter().map(|(old, new)| (*old, *new)).collect(),
            removed: self.removed.iter().map(|(person, stamp)| (*person, *stamp)).collect(),
            friends: self.friends.iter().map(|(person, friend)| summary(person, friend)).collect(),
        }
    }

    pub(crate) fn bonds_in_parts(&self) -> Vec<Bonds> {
        let Bonds { finding, tickets, rollovers, moved, removed, friends } = self.bonds();
        let budget = crate::messages::MAX_MESSAGE / 4;
        let (mut friends, mut moved, mut removed) = (
            crate::messages::batches_within(friends, budget).into_iter(),
            crate::messages::batches_within(moved, budget).into_iter(),
            crate::messages::batches_within(removed, budget).into_iter(),
        );
        let mut parts: Vec<Bonds> = rollovers
            .into_iter()
            .map(|rollover| Bonds {
                finding,
                tickets: Vec::new(),
                rollovers: vec![rollover],
                moved: Vec::new(),
                removed: Vec::new(),
                friends: Vec::new(),
            })
            .collect();
        parts.push(Bonds {
            finding,
            tickets,
            rollovers: Vec::new(),
            moved: moved.next().unwrap_or_default(),
            removed: removed.next().unwrap_or_default(),
            friends: friends.next().unwrap_or_default(),
        });
        loop {
            let (m, r, f) = (moved.next(), removed.next(), friends.next());
            if m.is_none() && r.is_none() && f.is_none() {
                return parts;
            }
            parts.push(Bonds {
                finding,
                tickets: Vec::new(),
                rollovers: Vec::new(),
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
        let joining = std::mem::take(&mut self.joining);
        let mut changed = joining;
        self.synced = now;
        let ahead = |stamp: &Stamp| stamp.at > now.saturating_add(crate::identity::SKEW);
        if bonds.finding.version <= self.own && (joining || bonds.finding > self.finding) {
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
        for (statement, list, followed) in bonds.rollovers {
            if statement.to() != list.person() || list.verify().is_err() || statement.verify().is_err() {
                continue;
            }
            if self.local_person().is_none_or(|me| me != statement.to()) {
                continue;
            }
            self.start_rollover(statement.clone(), list);
            if let Some(pending) = self.rollovers.iter_mut().find(|p| p.statement == statement) {
                let before = pending.followed.len();
                pending.followed.extend(followed);
                changed |= pending.followed.len() != before;
            }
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
                    if list.follows(&friend.list, now) {
                        friend.list = list;
                        changed = true;
                    }
                    changed |= take_summary(friend, &summary, own);
                }
                None if summary.mine.version <= own => {
                    let mut friend = Friend::new(summary.name.clone(), list, None, summary.mine, None, summary.stamp);
                    take_summary(&mut friend, &summary, own);
                    self.friends.insert(summary.person, friend);
                    changed = true;
                }
                None => {}
            }
        }
        changed |= self.settle_moves();
        if changed {
            self.revision += 1;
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
    changed |= Keyed::take(&mut friend.mine, summary.mine, own);
    let verified = friend.list.version();
    for (known, offered) in [(&mut friend.theirs, summary.theirs), (&mut friend.finding, summary.finding)] {
        if let Some(offered) = offered
            && offered.version <= verified
            && known.is_none_or(|k| offered > k)
        {
            *known = Some(offered);
            changed = true;
        }
    }
    changed
}
