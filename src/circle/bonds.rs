use super::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub(crate) struct Stamp {
    pub(super) at: u64,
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
    shown_as: String,
    list: u64,
    mine: Keyed,
    theirs: Option<Keyed>,
    finding: Option<Keyed>,
    recovery: Option<crate::RecoveryKey>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Page {
    Bonds(Box<Bonds>),
    Bonded(Vec<(Summary, DeviceList)>),
    Lists(Vec<DeviceList>),
}

pub(crate) fn digest(pages: &[Page]) -> [u8; 32] {
    let mut hasher = blake3::Hasher::new();
    for page in pages {
        let bytes = postcard::to_stdvec(page).expect("a page encodes");
        hasher.update(&(bytes.len() as u64).to_be_bytes());
        hasher.update(&bytes);
    }
    *hasher.finalize().as_bytes()
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Bonds {
    finding: Keyed,
    tickets: Vec<Ticket>,
    rollovers: Vec<(Rollover, DeviceList, Vec<PersonId>)>,
    moved: Vec<(PersonId, PersonId)>,
    removed: Vec<(PersonId, Stamp)>,
    friends: Vec<Summary>,
    asks: Vec<(PersonId, super::requests::Ask)>,
    recovery: Option<(PersonId, crate::RecoveryKey)>,
    announcing: Vec<super::recovery::Announce>,
    profile: Option<super::OwnProfile>,
    marks: Vec<(PersonId, super::Mark)>,
}

fn summary(person: &PersonId, friend: &Friend) -> Summary {
    Summary {
        person: *person,
        stamp: friend.stamp,
        name: friend.name.clone(),
        shown_as: friend.shown_as.clone(),
        list: friend.list.version(),
        mine: friend.mine,
        theirs: friend.theirs,
        finding: friend.finding,
        recovery: friend.recovery,
    }
}

impl Circle {
    pub(crate) fn revision(&self) -> u64 {
        self.revision
    }

    pub(crate) fn bonds_in_parts(&self) -> Vec<Bonds> {
        if self.joining.is_some() {
            return Vec::new();
        }
        let budget = crate::messages::MAX_MESSAGE / 4;
        let part = |tickets, rollovers, moved, removed, friends| Bonds {
            finding: self.finding,
            tickets,
            rollovers,
            moved,
            removed,
            friends,
            asks: Vec::new(),
            recovery: self.offered_recovery(),
            announcing: self.announcing.clone(),
            profile: self.profile.clone(),
            marks: Vec::new(),
        };
        let newest_first = self.rollovers.iter().rev().map(|p| (p.statement.clone(), p.list.clone(), p.followed.iter().copied().collect()));
        let mut parts: Vec<Bonds> = newest_first.map(|r| part(Vec::new(), vec![r], Vec::new(), Vec::new(), Vec::new())).collect();
        let summaries = self.friends.iter().map(|(person, friend)| summary(person, friend)).collect();
        let moves = self.moved.iter().map(|(old, new)| (*old, *new)).collect();
        let tombstones = self.removed.iter().map(|(person, stamp)| (*person, *stamp)).collect();
        let mut friends = crate::messages::batches_within(summaries, budget).into_iter();
        let mut moved = crate::messages::batches_within(moves, budget).into_iter();
        let mut removed = crate::messages::batches_within(tombstones, budget).into_iter();
        let mut tickets = Some(self.tickets.clone());
        for marks in crate::messages::batches_within(self.all_marks(), budget) {
            parts.push(Bonds { marks, ..part(Vec::new(), Vec::new(), Vec::new(), Vec::new(), Vec::new()) });
        }
        for asks in crate::messages::batches_within(self.asks(), budget) {
            parts.push(Bonds { asks, ..part(Vec::new(), Vec::new(), Vec::new(), Vec::new(), Vec::new()) });
        }
        loop {
            let (m, r, f) = (moved.next(), removed.next(), friends.next());
            if m.is_none() && r.is_none() && f.is_none() && tickets.is_none() {
                return parts;
            }
            parts.push(part(
                tickets.take().unwrap_or_default(),
                Vec::new(),
                m.unwrap_or_default(),
                r.unwrap_or_default(),
                f.unwrap_or_default(),
            ));
        }
    }

    pub(crate) fn bonded(&self, wanted: &[PersonId]) -> Vec<(Summary, DeviceList)> {
        wanted.iter().filter_map(|person| self.friends.get(person).map(|f| (summary(person, f), f.list.clone()))).collect()
    }

    pub(crate) fn merge_bonds(&mut self, bonds: Bonds, now: u64) -> Vec<PersonId> {
        let mut changed = false;
        self.synced = now;
        let ahead = |stamp: &Stamp| stamp.at > now.saturating_add(crate::identity::SKEW);
        if bonds.finding.version <= self.own && bonds.finding > self.finding {
            self.finding = bonds.finding;
            changed = true;
        }
        changed |= self.merge_tickets(bonds.tickets, now);
        changed |= self.merge_marks(bonds.marks, now);
        for (person, stamp) in bonds.removed.into_iter().filter(|(_, stamp)| !ahead(stamp)) {
            changed |= self.take_tombstone(person, stamp);
        }
        let offered =
            bonds.rollovers.into_iter().map(|(statement, list, followed)| (statement, list, followed.into_iter().collect())).collect();
        changed |= self.take_rollovers(offered);
        changed |= self.merge_asks(bonds.asks, now);
        changed |= self.take_recovery(bonds.recovery);
        changed |= self.take_announcements(bonds.announcing, now);
        changed |= self.take_profile(bonds.profile, now);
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

    pub(crate) fn snapshot(&self) -> Vec<Page> {
        let mut pages: Vec<Page> = self.bonds_in_parts().into_iter().map(|bonds| Page::Bonds(Box::new(bonds))).collect();
        let everyone: Vec<PersonId> = self.friends.keys().copied().collect();
        pages.extend(crate::messages::batches(self.bonded(&everyone)).into_iter().map(Page::Bonded));
        pages
    }

    pub(crate) fn take_snapshot(&mut self, pages: Vec<Page>, now: u64) {
        let joining = self.joining.take();
        for page in pages {
            match page {
                Page::Bonds(bonds) => {
                    self.merge_bonds(*bonds, now);
                }
                Page::Bonded(entries) => self.merge_bonded(entries, now),
                Page::Lists(_) => {}
            }
        }
        if joining.is_some() {
            self.settle_rollovers();
        }
        self.revision += 1;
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
        friend.shown_as = summary.shown_as.clone();
        changed = true;
    } else if friend.shown_as.is_empty() && !summary.shown_as.is_empty() {
        friend.shown_as = summary.shown_as.clone();
        changed = true;
    }
    changed |= Keyed::take(&mut friend.mine, summary.mine, own);
    if friend.recovery.is_none() && summary.recovery.is_some() {
        friend.recovery = summary.recovery;
        changed = true;
    }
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
