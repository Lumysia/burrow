use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

use crate::{DeviceList, DevicePublic, Letter, PersonId, Rollover, items::ItemQueue, records::LETTERS, seeds::Seeds, suite::CryptoError};

mod bonds;

use bonds::Stamp;
pub(crate) use bonds::{Bonds, Summary};

const SEEN: usize = 64;
const AWAY: u64 = 7 * 24 * 60 * 60;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub(crate) struct Keyed {
    pub(crate) lists: u64,
    pub(crate) count: u64,
    pub(crate) secret: [u8; 32],
}

impl Keyed {
    pub(crate) fn first(lists: u64, secret: [u8; 32]) -> Self {
        Self { lists, count: 0, secret }
    }

    fn next(&self, lists: u64) -> Self {
        let secret = crate::suite::random();
        if lists > self.lists {
            Self::first(lists, secret)
        } else {
            Self { lists: self.lists, count: self.count.saturating_add(1), secret }
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Friend {
    pub name: String,
    pub list: DeviceList,
    pub(crate) finding: Option<Keyed>,
    pub(crate) pair: Keyed,
    told: Option<(Keyed, Keyed)>,
    outbox: Vec<Letter>,
    next_letter: u64,
    seen: BTreeMap<iroh::EndpointId, BTreeSet<u64>>,
    ack_due: BTreeMap<iroh::EndpointId, u64>,
    pub push: BTreeMap<iroh::EndpointId, Vec<crate::PushTarget>>,
    stamp: Stamp,
}

impl Friend {
    fn new(name: String, list: DeviceList, finding: Option<Keyed>, pair: Keyed, stamp: Stamp) -> Self {
        Friend {
            name,
            list,
            finding,
            pair,
            told: None,
            outbox: Vec::new(),
            next_letter: 1,
            seen: BTreeMap::new(),
            ack_due: BTreeMap::new(),
            push: BTreeMap::new(),
            stamp,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Circle {
    finding: Keyed,
    tickets: Vec<Ticket>,
    friends: BTreeMap<PersonId, Friend>,
    moved: BTreeMap<PersonId, PersonId>,
    removed: BTreeMap<PersonId, Stamp>,
    #[serde(skip)]
    revision: u64,
    #[serde(skip)]
    own: u64,
    synced: u64,
    rollovers: Vec<PendingRollover>,
    pub(crate) items: ItemQueue,
    pub(crate) seeds: Seeds,
    pub(crate) push: Vec<crate::PushTarget>,
    pub own_push: BTreeMap<iroh::EndpointId, Vec<crate::PushTarget>>,
    pub(crate) access: crate::access::Access,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Ticket {
    secret: [u8; 32],
    expires: u64,
}

const FORMAT: u16 = 1;

pub const TICKET_LIFE: u64 = 7 * 24 * 60 * 60;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct PendingRollover {
    statement: Rollover,
    list: DeviceList,
    waiting: BTreeSet<PersonId>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Seen {
    Stranger,
    Current,
    Updated,
    Gap(u64),
    Stale,
}

fn replace_list(friend: &mut Friend, list: DeviceList, own: u64) {
    let dropped = friend.list.devices().iter().any(|old| list.find(&old.device.endpoint).is_none());
    friend.list = list;
    if dropped {
        friend.pair = friend.pair.next(own.saturating_add(friend.list.version()));
    }
}

impl Circle {
    pub fn new() -> Self {
        Self {
            finding: Keyed::first(0, crate::suite::random()),
            tickets: Vec::new(),
            friends: BTreeMap::new(),
            moved: BTreeMap::new(),
            removed: BTreeMap::new(),
            revision: 0,
            own: 0,
            synced: 0,
            rollovers: Vec::new(),
            items: ItemQueue::default(),
            seeds: Seeds::default(),
            push: Vec::new(),
            own_push: BTreeMap::new(),
            access: crate::access::Access::default(),
        }
    }

    pub(crate) fn finding(&self) -> &Keyed {
        &self.finding
    }

    pub(crate) fn for_new_device(&self) -> Circle {
        let mut circle = self.clone();
        for friend in circle.friends.values_mut() {
            friend.told = None;
            friend.outbox.clear();
            friend.next_letter = 1;
            friend.seen.clear();
            friend.ack_due.clear();
            friend.push.clear();
        }
        circle.rollovers.clear();
        circle.synced = 0;
        circle.items = ItemQueue::default();
        circle.seeds = Seeds::default();
        circle.push.clear();
        circle.own_push.clear();
        circle.access = crate::access::Access::default();
        circle
    }

    pub(crate) fn away_long(&self, now: u64) -> bool {
        self.synced != 0 && now.saturating_sub(self.synced) > AWAY
    }

    pub(crate) fn set_own(&mut self, version: u64) {
        self.own = version;
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(&(FORMAT, self)).expect("encodes")
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CryptoError> {
        let (format, circle): (u16, Circle) = crate::strict(bytes).ok_or(CryptoError::Malformed)?;
        if format != FORMAT {
            return Err(CryptoError::Malformed);
        }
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

    pub(crate) fn add(&mut self, name: String, list: DeviceList, finding: Option<Keyed>, pair: [u8; 32]) {
        let stamp = Stamp::after(crate::now(), self.removed.get(&list.person()).copied());
        let finding = finding.filter(|f| f.lists <= list.version());
        let pair = Keyed::first(self.own.saturating_add(list.version()), pair);
        self.friends.insert(list.person(), Friend::new(name, list, finding, pair, stamp));
        self.revision += 1;
    }

    pub(crate) fn queue_letter(&mut self, person: &PersonId, body: Vec<u8>, now: u64) -> Option<Vec<Letter>> {
        let friend = self.friends.get_mut(person)?;
        friend.outbox.push(Letter { number: friend.next_letter, sent: now, body });
        friend.next_letter += 1;
        let extra = friend.outbox.len().saturating_sub(LETTERS);
        friend.outbox.drain(..extra);
        Some(friend.outbox.clone())
    }

    pub(crate) fn outbox(&self, person: &PersonId) -> Vec<Letter> {
        self.friends.get(person).map(|f| f.outbox.clone()).unwrap_or_default()
    }

    pub(crate) fn outboxes(&self) -> Vec<(PersonId, [u8; 32], Vec<Letter>)> {
        self.friends.iter().filter(|(_, f)| !f.outbox.is_empty()).map(|(p, f)| (*p, f.pair.secret, f.outbox.clone())).collect()
    }

    pub(crate) fn receive_letters(&mut self, person: &PersonId, from: iroh::EndpointId, letters: Vec<Letter>) -> Vec<Letter> {
        let Some(friend) = self.friends.get_mut(person) else {
            return Vec::new();
        };
        if friend.list.find(&from).is_none() {
            return Vec::new();
        }
        let list = &friend.list;
        friend.seen.retain(|device, _| list.find(device).is_some());
        friend.ack_due.retain(|device, _| list.find(device).is_some());
        let seen = friend.seen.entry(from).or_default();
        let fresh: Vec<Letter> = letters.into_iter().filter(|l| !seen.contains(&l.number)).collect();
        for letter in &fresh {
            seen.insert(letter.number);
            let due = friend.ack_due.entry(from).or_default();
            *due = (*due).max(letter.number);
        }
        while seen.len() > SEEN {
            seen.pop_first();
        }
        fresh
    }

    pub(crate) fn ack_due(&self, person: &PersonId) -> Vec<(iroh::EndpointId, u64)> {
        self.friends.get(person).map(|f| f.ack_due.iter().map(|(device, up_to)| (*device, *up_to)).collect()).unwrap_or_default()
    }

    pub(crate) fn acked_by_me(&mut self, person: &PersonId, device: &iroh::EndpointId, up_to: u64) {
        if let Some(friend) = self.friends.get_mut(person)
            && friend.ack_due.get(device) == Some(&up_to)
        {
            friend.ack_due.remove(device);
        }
    }

    pub(crate) fn acked(&mut self, person: &PersonId, up_to: u64) -> bool {
        let Some(friend) = self.friends.get_mut(person) else {
            return false;
        };
        let before = friend.outbox.len();
        friend.outbox.retain(|l| l.number > up_to);
        friend.outbox.len() != before
    }

    pub(crate) fn ticket(&mut self, now: u64) -> [u8; 32] {
        self.tickets.retain(|t| t.expires > now);
        match self.tickets.iter().find(|t| t.expires > now.saturating_add(TICKET_LIFE / 2)) {
            Some(ticket) => ticket.secret,
            None => {
                let secret = crate::suite::random();
                self.tickets.push(Ticket { secret, expires: now.saturating_add(TICKET_LIFE) });
                self.revision += 1;
                secret
            }
        }
    }

    pub(crate) fn tickets(&self, now: u64) -> Vec<[u8; 32]> {
        self.tickets.iter().filter(|t| t.expires > now).map(|t| t.secret).collect()
    }

    pub(crate) fn valid_ticket(&self, ticket: &[u8; 32], now: u64) -> bool {
        self.tickets.iter().any(|t| t.expires > now && bool::from(subtle::ConstantTimeEq::ct_eq(&t.secret[..], &ticket[..])))
    }

    pub(crate) fn rotate_finding(&mut self) {
        self.finding = self.finding.next(self.own);
        self.revision += 1;
    }

    pub(crate) fn rekey(&mut self) {
        self.rotate_finding();
        let own = self.own;
        for friend in self.friends.values_mut() {
            friend.pair = friend.pair.next(own.saturating_add(friend.list.version()));
        }
    }

    pub(crate) fn fresh_keys(&mut self) {
        self.finding = Keyed::first(self.own, crate::suite::random());
        let own = self.own;
        for friend in self.friends.values_mut() {
            friend.pair = Keyed::first(own.saturating_add(friend.list.version()), crate::suite::random());
        }
        self.revision += 1;
    }

    pub(crate) fn keys_for(&self, person: &PersonId) -> Option<(Keyed, Keyed)> {
        let friend = self.friends.get(person)?;
        let keys = (self.finding, friend.pair);
        (friend.told != Some(keys)).then_some(keys)
    }

    pub(crate) fn told(&mut self, person: &PersonId, keys: (Keyed, Keyed)) {
        if let Some(friend) = self.friends.get_mut(person) {
            friend.told = Some(keys);
        }
    }

    pub(crate) fn learn_keys(&mut self, person: &PersonId, finding: Keyed, pair: Keyed) {
        let own = self.own;
        let Some(friend) = self.friends.get_mut(person) else { return };
        if finding.lists <= friend.list.version() && friend.finding.is_none_or(|known| finding > known) {
            friend.finding = Some(finding);
        }
        if pair.lists <= own.saturating_add(friend.list.version()) && pair > friend.pair {
            friend.pair = pair;
        }
        if pair < friend.pair {
            friend.told = None;
        }
        self.revision += 1;
    }

    fn forget(&mut self, person: &PersonId) -> Option<Friend> {
        for pending in &mut self.rollovers {
            pending.waiting.remove(person);
        }
        self.rollovers.retain(|p| !p.waiting.is_empty());
        let friend = self.friends.remove(person)?;
        self.revision += 1;
        let endpoints: Vec<_> = friend.list.devices().iter().map(|e| e.device.endpoint).collect();
        self.items.forget(&endpoints);
        self.seeds.forget_friend(person);
        self.access.forget_person(person);
        Some(friend)
    }

    pub(crate) fn remove(&mut self, person: &PersonId) -> bool {
        let Some(friend) = self.forget(person) else {
            return false;
        };
        let stamp = Stamp::after(crate::now(), Some(friend.stamp.max(self.removed.get(person).copied().unwrap_or(friend.stamp))));
        self.removed.insert(*person, stamp);
        self.keep_tombstones();
        true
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
        if list.follows(&friend.list, now) {
            replace_list(friend, list.clone(), self.own);
            self.revision += 1;
            return Seen::Updated;
        }
        if list.version() > friend.list.version() && list.issued() <= now.saturating_add(crate::identity::SKEW) {
            return Seen::Gap(friend.list.version());
        }
        match friend.list.find(&device.endpoint) {
            Some(entry) if entry.device == *device => Seen::Current,
            _ => Seen::Stale,
        }
    }

    pub(crate) fn extend(&mut self, presented: &DeviceList, between: &[DeviceList], now: u64) -> bool {
        let Some(friend) = self.friends.get_mut(&presented.person()) else {
            return false;
        };
        if !presented.follows_through(&friend.list, between, now) {
            return false;
        }
        replace_list(friend, presented.clone(), self.own);
        self.revision += 1;
        true
    }

    pub(crate) fn set_push(&mut self, person: &PersonId, endpoint: iroh::EndpointId, targets: Vec<crate::PushTarget>) {
        if let Some(friend) = self.friends.get_mut(person) {
            if targets.is_empty() {
                friend.push.remove(&endpoint);
            } else {
                friend.push.insert(endpoint, targets);
            }
        }
    }

    pub(crate) fn set_own_push(&mut self, endpoint: iroh::EndpointId, targets: Vec<crate::PushTarget>, ours: Option<&DeviceList>) {
        self.own_push.retain(|known, _| ours.is_some_and(|l| l.find(known).is_some()));
        if targets.is_empty() || ours.is_none_or(|l| l.find(&endpoint).is_none()) {
            self.own_push.remove(&endpoint);
        } else {
            self.own_push.insert(endpoint, targets);
        }
    }

    pub(crate) fn knows(&self, person: &PersonId, device: &DevicePublic) -> bool {
        self.friends.get(person).and_then(|f| f.list.find(&device.endpoint)).is_some_and(|e| e.device == *device)
    }

    pub(crate) fn start_rollover(&mut self, statement: Rollover, list: DeviceList) {
        let waiting = self.friends.keys().copied().collect();
        self.rollovers.push(PendingRollover { statement, list, waiting });
    }

    pub(crate) fn rollovers_for(&self, person: &PersonId) -> Vec<(Rollover, DeviceList)> {
        self.rollovers.iter().filter(|p| p.waiting.contains(person)).map(|p| (p.statement.clone(), p.list.clone())).collect()
    }

    pub(crate) fn rollover_followed(&mut self, person: &PersonId, to: &PersonId) {
        for pending in self.rollovers.iter_mut().filter(|p| &p.statement.to() == to) {
            pending.waiting.remove(person);
        }
        self.rollovers.retain(|p| !p.waiting.is_empty());
    }

    pub(crate) fn waiting_for_rollover(&self) -> Vec<PersonId> {
        self.rollovers.iter().flat_map(|p| p.waiting.iter().copied()).collect::<BTreeSet<_>>().into_iter().collect()
    }

    pub(crate) fn roll_over(&mut self, rollover: &Rollover, list: &DeviceList, now: u64) -> Result<PersonId, CryptoError> {
        let old = rollover.from();
        let friend = self.friends.get(&old).ok_or(CryptoError::Signature)?;
        rollover.follows(&friend.list, now)?;
        list.verify()?;
        if list.person() != rollover.to() || list.key() != rollover.new_key() {
            return Err(CryptoError::Signature);
        }
        let pair = Keyed::first(self.own.saturating_add(list.version()), crate::suite::random());
        let friend = Friend { list: list.clone(), finding: None, pair, told: None, ..friend.clone() };
        self.friends.remove(&old);
        self.moved.insert(old, rollover.to());
        self.friends.insert(rollover.to(), friend);
        self.revision += 1;
        Ok(rollover.to())
    }
}

impl Drop for Circle {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.finding.secret.zeroize();
        for ticket in &mut self.tickets {
            ticket.secret.zeroize();
        }
        for friend in self.friends.values_mut() {
            friend.pair.secret.zeroize();
            if let Some(finding) = &mut friend.finding {
                finding.secret.zeroize();
            }
            for letter in &mut friend.outbox {
                letter.body.zeroize();
            }
        }
    }
}

impl Default for Circle {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests;
