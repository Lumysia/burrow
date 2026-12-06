use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

use crate::{DeviceList, DevicePublic, Letter, PersonId, Rollover, items::ItemQueue, records::LETTERS, seeds::Seeds, suite::CryptoError};

const SEEN: usize = 64;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Friend {
    pub name: String,
    pub list: DeviceList,
    pub(crate) finding: Option<[u8; 32]>,
    pub(crate) pair: [u8; 32],
    told: Option<u64>,
    outbox: Vec<Letter>,
    next_letter: u64,
    seen: BTreeSet<u64>,
    ack_due: Option<u64>,
    pub push: BTreeMap<iroh::EndpointId, Vec<crate::PushTarget>>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Circle {
    finding: [u8; 32],
    finding_version: u64,
    tickets: Vec<Ticket>,
    friends: BTreeMap<PersonId, Friend>,
    moved: BTreeMap<PersonId, PersonId>,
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

impl Circle {
    pub fn new() -> Self {
        Self {
            finding: crate::suite::random(),
            finding_version: 0,
            tickets: Vec::new(),
            friends: BTreeMap::new(),
            moved: BTreeMap::new(),
            rollovers: Vec::new(),
            items: ItemQueue::default(),
            seeds: Seeds::default(),
            push: Vec::new(),
            own_push: BTreeMap::new(),
            access: crate::access::Access::default(),
        }
    }

    pub(crate) fn finding(&self) -> &[u8; 32] {
        &self.finding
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

    pub(crate) fn add(&mut self, name: String, list: DeviceList, finding: Option<[u8; 32]>, pair: [u8; 32]) {
        self.friends.insert(
            list.person(),
            Friend {
                name,
                list,
                finding,
                pair,
                told: None,
                outbox: Vec::new(),
                next_letter: 1,
                seen: BTreeSet::new(),
                ack_due: None,
                push: BTreeMap::new(),
            },
        );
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
        self.friends.iter().filter(|(_, f)| !f.outbox.is_empty()).map(|(p, f)| (*p, f.pair, f.outbox.clone())).collect()
    }

    pub(crate) fn receive_letters(&mut self, person: &PersonId, letters: Vec<Letter>) -> Vec<Letter> {
        let Some(friend) = self.friends.get_mut(person) else {
            return Vec::new();
        };
        let fresh: Vec<Letter> = letters.into_iter().filter(|l| !friend.seen.contains(&l.number)).collect();
        for letter in &fresh {
            friend.seen.insert(letter.number);
            friend.ack_due = friend.ack_due.max(Some(letter.number));
        }
        while friend.seen.len() > SEEN {
            friend.seen.pop_first();
        }
        fresh
    }

    pub(crate) fn ack_due(&self, person: &PersonId) -> Option<u64> {
        self.friends.get(person)?.ack_due
    }

    pub(crate) fn acked_by_me(&mut self, person: &PersonId) {
        if let Some(friend) = self.friends.get_mut(person) {
            friend.ack_due = None;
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
        self.finding = crate::suite::random();
        self.finding_version += 1;
    }

    pub(crate) fn untold(&self, person: &PersonId) -> bool {
        self.friends.get(person).is_some_and(|f| f.told != Some(self.finding_version))
    }

    pub(crate) fn told(&mut self, person: &PersonId) {
        let version = self.finding_version;
        if let Some(friend) = self.friends.get_mut(person) {
            friend.told = Some(version);
        }
    }

    pub(crate) fn learn_finding(&mut self, person: &PersonId, finding: [u8; 32]) -> bool {
        match self.friends.get_mut(person) {
            Some(friend) if friend.finding != Some(finding) => {
                friend.finding = Some(finding);
                true
            }
            _ => false,
        }
    }

    pub(crate) fn remove(&mut self, person: &PersonId) -> bool {
        for pending in &mut self.rollovers {
            pending.waiting.remove(person);
        }
        self.rollovers.retain(|p| !p.waiting.is_empty());
        let Some(friend) = self.friends.remove(person) else {
            return false;
        };
        let endpoints: Vec<_> = friend.list.devices().iter().map(|e| e.device.endpoint).collect();
        self.items.forget(&endpoints);
        self.seeds.forget_friend(person);
        self.access.forget_person(person);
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
            friend.list = list.clone();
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
        friend.list = presented.clone();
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
        let friend = Friend { list: list.clone(), ..friend.clone() };
        self.friends.remove(&old);
        self.moved.insert(old, rollover.to());
        self.friends.insert(rollover.to(), friend);
        Ok(rollover.to())
    }
}

impl Drop for Circle {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.finding.zeroize();
        for ticket in &mut self.tickets {
            ticket.secret.zeroize();
        }
        for friend in self.friends.values_mut() {
            friend.pair.zeroize();
            friend.finding.zeroize();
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
        let mut circle = Circle::new();
        circle.add("Haru".into(), both.clone(), Some([1; 32]), [2; 32]);
        let now = crate::now();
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
        let now = crate::now();
        assert!(second.follows(&first, now));
        assert!(!second.follows(&first, now - 2 * crate::identity::SKEW), "issued in the future");
        let stray = identity.list(vec![entry(&phone)]).changed(&identity, |_| {});
        assert!(!stray.follows(&first, now), "version 2 that does not name version 1");
    }

    #[test]
    fn a_jump_is_taken_only_with_every_list_between() {
        let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
        let first = identity.list(vec![entry(&phone)]);
        let second = first.changed(&identity, |d| d.push(entry(&laptop)));
        let third = second.changed(&identity, |d| d.retain(|e| e.device.endpoint == phone.endpoint()));
        let mut circle = Circle::new();
        circle.add("Haru".into(), first.clone(), Some([1; 32]), [2; 32]);
        let now = crate::now();
        assert_eq!(circle.see(&third, &phone.public(), now), Seen::Gap(1));
        let forged = identity.list(vec![entry(&phone), entry(&laptop)]).changed(&identity, |_| {}).changed(&identity, |_| {});
        assert!(!circle.extend(&forged, &[], now), "version 3 with no link to version 1");
        assert!(!circle.extend(&third, &[], now), "the list between is missing");
        assert!(circle.extend(&third, &[second], now));
        assert_eq!(circle.friend(&identity.id()).map(|f| f.list.clone()), Some(third));
    }

    #[test]
    fn tickets_expire_and_a_rotation_must_be_told() {
        let mut circle = Circle::new();
        let now = crate::now();
        let ticket = circle.ticket(now);
        assert_eq!(circle.ticket(now + 60), ticket, "one ticket at a time");
        assert!(circle.valid_ticket(&ticket, now + 60));
        assert!(!circle.valid_ticket(&[0; 32], now));
        assert!(!circle.valid_ticket(&ticket, now + TICKET_LIFE), "expired");
        assert_ne!(circle.ticket(now + TICKET_LIFE), ticket);

        let (identity, phone) = (Identity::generate(), Device::generate());
        circle.add("Haru".into(), identity.list(vec![entry(&phone)]), Some([1; 32]), [2; 32]);
        assert!(circle.untold(&identity.id()));
        circle.told(&identity.id());
        assert!(!circle.untold(&identity.id()));
        let before = *circle.finding();
        circle.rotate_finding();
        assert_ne!(*circle.finding(), before);
        assert!(circle.untold(&identity.id()), "the new finding secret goes to remaining friends");
    }

    #[test]
    fn friends_follow_a_rollover_once() {
        let (old, new, phone) = (Identity::generate(), Identity::generate(), Device::generate());
        let list = old.list(vec![entry(&phone)]);
        let mut circle = Circle::new();
        circle.add("Haru".into(), list.clone(), Some([1; 32]), [2; 32]);
        let now = crate::now();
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
