use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

use crate::{DeviceList, DevicePublic, Letter, PersonId, Rollover, items::ItemQueue, records::LETTERS, seeds::Seeds, suite::CryptoError};

mod bonds;
mod invites;
mod letters;
mod marks;
mod names;
pub(crate) mod notes;
mod probation;
mod profile;
pub(crate) mod recovery;
mod requests;
mod rollovers;
pub(crate) mod sent;
pub(crate) use requests::Asked;

use bonds::Stamp;
pub(crate) use bonds::{Bonds, Page, Summary, digest};
use invites::Ticket;
pub use invites::{InviteState, invite_id};
pub use marks::Mark;
pub(crate) use names::{Colored, MAX_COLOR, Named, color_fits};
pub(crate) use profile::MAX_NAME;
pub use profile::OwnProfile;

const SEEN: usize = 64;
const AWAY: u64 = 7 * 24 * 60 * 60;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub(crate) struct Keyed {
    pub(crate) version: u64,
    pub(crate) count: u64,
    pub(crate) secret: [u8; 32],
}

impl Keyed {
    pub(crate) fn fresh(version: u64) -> Self {
        Self { version, count: 0, secret: crate::suite::random() }
    }

    fn next(&self, version: u64) -> Self {
        if version > self.version {
            Self::fresh(version)
        } else {
            Self { count: self.count.saturating_add(1), ..Self::fresh(self.version) }
        }
    }

    fn take(known: &mut Keyed, offered: Keyed, verified: u64) -> bool {
        let fits = offered.version <= verified && offered > *known;
        if fits {
            *known = offered;
        }
        fits
    }
}

fn pair_of(me: &PersonId, mine: &Keyed, them: &PersonId, theirs: &Keyed) -> [u8; 32] {
    let (first, second) = if me.to_bytes() < them.to_bytes() { (mine, theirs) } else { (theirs, mine) };
    crate::suite::derive(crate::suite::SUITE_1, "pair", &[&first.secret, &second.secret])
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Friend {
    pub name: String,
    pub list: DeviceList,
    pub(crate) finding: Option<Keyed>,
    pub(crate) mine: Keyed,
    pub(crate) theirs: Option<Keyed>,
    pub(crate) recovery: Option<crate::RecoveryKey>,
    pub(crate) shown_as: String,
    outbox: Vec<Letter>,
    next_letter: u64,
    seen: BTreeMap<iroh::EndpointId, BTreeSet<u64>>,
    ack_due: BTreeMap<iroh::EndpointId, u64>,
    pub push: BTreeMap<iroh::EndpointId, Vec<crate::PushTarget>>,
    stamp: Stamp,
}

impl Friend {
    pub fn has_recovery_key(&self) -> bool {
        self.recovery.is_some()
    }

    fn new(name: String, list: DeviceList, finding: Option<Keyed>, mine: Keyed, theirs: Option<Keyed>, stamp: Stamp) -> Self {
        Friend {
            name,
            list,
            finding,
            mine,
            theirs,
            recovery: None,
            shown_as: String::new(),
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
    rolled: BTreeMap<PersonId, (Rollover, DeviceList)>,
    removed: BTreeMap<PersonId, Stamp>,
    #[serde(skip)]
    revision: u64,
    #[serde(skip)]
    own: u64,
    #[serde(skip)]
    me: Option<PersonId>,
    synced: u64,
    rollovers: Vec<PendingRollover>,
    joining: Option<()>,
    pub(crate) items: ItemQueue,
    pub(crate) seeds: Seeds,
    pub(crate) push: Vec<crate::PushTarget>,
    pub own_push: BTreeMap<iroh::EndpointId, Vec<crate::PushTarget>>,
    pub(crate) access: crate::access::Access,
    farewells: BTreeMap<PersonId, DeviceList>,
    welcomes: BTreeMap<PersonId, [u8; 32]>,
    asks: BTreeMap<PersonId, requests::Ask>,
    recovery: Option<(PersonId, crate::RecoveryKey)>,
    pub(crate) recovering: Option<recovery::Recovering>,
    pub(crate) announcing: Vec<recovery::Announce>,
    profile: Option<OwnProfile>,
    marks: BTreeMap<PersonId, marks::Mark>,
    #[serde(skip)]
    names: BTreeMap<iroh::EndpointId, names::Named>,
    #[serde(skip)]
    colors: BTreeMap<iroh::EndpointId, names::Colored>,
    #[serde(skip)]
    pub(crate) receive: crate::receive::ReceiveKeys,
    #[serde(skip)]
    pub(crate) mailboxes: crate::mailbox::Mailboxes,
    #[serde(skip)]
    notes: notes::Notes,
    #[serde(skip)]
    sent: sent::SentMarks,
    #[serde(skip)]
    pub(crate) mail: crate::mail::MailBook,
    probation: Option<crate::DevicePublic>,
}

const FORMAT: u16 = 9;
const FORMAT_WITHOUT_MAIL: u16 = 8;
const FORMAT_WITHOUT_SENT: u16 = 7;
const FORMAT_WITHOUT_NOTES: u16 = 6;
const FORMAT_WITHOUT_MAILBOXES: u16 = 5;
const FORMAT_WITHOUT_RECEIVE: u16 = 4;
const FORMAT_WITHOUT_COLORS: u16 = 3;
const FORMAT_WITHOUT_NAMES: u16 = 2;
const MAX_FAREWELLS: usize = 256;

pub const TICKET_LIFE: u64 = 7 * 24 * 60 * 60;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct PendingRollover {
    statement: Rollover,
    list: DeviceList,
    followed: BTreeSet<PersonId>,
}

const PENDING_ROLLOVERS: usize = 4;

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
            finding: Keyed::fresh(0),
            tickets: Vec::new(),
            friends: BTreeMap::new(),
            moved: BTreeMap::new(),
            rolled: BTreeMap::new(),
            removed: BTreeMap::new(),
            revision: 0,
            own: 0,
            me: None,
            synced: 0,
            rollovers: Vec::new(),
            joining: None,
            items: ItemQueue::default(),
            seeds: Seeds::default(),
            push: Vec::new(),
            own_push: BTreeMap::new(),
            access: crate::access::Access::default(),
            farewells: BTreeMap::new(),
            welcomes: BTreeMap::new(),
            asks: BTreeMap::new(),
            recovery: None,
            recovering: None,
            announcing: Vec::new(),
            profile: None,
            marks: BTreeMap::new(),
            names: BTreeMap::new(),
            colors: BTreeMap::new(),
            receive: crate::receive::ReceiveKeys::default(),
            mailboxes: crate::mailbox::Mailboxes::default(),
            notes: notes::Notes::default(),
            sent: sent::SentMarks::new(),
            mail: crate::mail::MailBook::default(),
            probation: None,
        }
    }

    pub(crate) fn finding(&self) -> &Keyed {
        &self.finding
    }

    pub(crate) fn joining(finding: Keyed) -> Circle {
        let mut circle = Circle::new();
        circle.finding = finding;
        circle.joining = Some(());
        circle
    }

    pub(crate) fn away_long(&self, now: u64) -> bool {
        self.synced != 0 && now.saturating_sub(self.synced) > AWAY
    }

    pub(crate) fn is_joining(&self) -> bool {
        self.joining.is_some()
    }

    pub(crate) fn set_own(&mut self, list: Option<&DeviceList>) {
        self.own = list.map_or(0, DeviceList::version);
        self.me = list.map(DeviceList::person);
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(&(FORMAT, self, &self.names, &self.colors, &self.receive, &self.mailboxes, &self.notes, &self.sent, &self.mail))
            .expect("encodes")
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CryptoError> {
        type Names = BTreeMap<iroh::EndpointId, names::Named>;
        type Colors = BTreeMap<iroh::EndpointId, names::Colored>;
        type Receive = crate::receive::ReceiveKeys;
        type Mailboxes = crate::mailbox::Mailboxes;
        type Mail = crate::mail::MailBook;
        let circle = if let Some((format, mut circle, names, colors, receive, mailboxes, notes, sent, mail)) =
            crate::strict::<(u16, Circle, Names, Colors, Receive, Mailboxes, notes::Notes, sent::SentMarks, Mail)>(bytes)
        {
            if format != FORMAT {
                return Err(CryptoError::Malformed);
            }
            (circle.names, circle.colors, circle.receive, circle.mailboxes, circle.notes, circle.sent, circle.mail) =
                (names, colors, receive, mailboxes, notes, sent, mail);
            circle
        } else if let Some((format, mut circle, names, colors, receive, mailboxes, notes, sent)) =
            crate::strict::<(u16, Circle, Names, Colors, Receive, Mailboxes, notes::Notes, sent::SentMarks)>(bytes)
        {
            if format != FORMAT_WITHOUT_MAIL {
                return Err(CryptoError::Malformed);
            }
            (circle.names, circle.colors, circle.receive, circle.mailboxes, circle.notes, circle.sent) =
                (names, colors, receive, mailboxes, notes, sent);
            circle
        } else if let Some((format, mut circle, names, colors, receive, mailboxes, notes)) =
            crate::strict::<(u16, Circle, Names, Colors, Receive, Mailboxes, notes::Notes)>(bytes)
        {
            if format != FORMAT_WITHOUT_SENT {
                return Err(CryptoError::Malformed);
            }
            (circle.names, circle.colors, circle.receive, circle.mailboxes, circle.notes) = (names, colors, receive, mailboxes, notes);
            circle
        } else if let Some((format, mut circle, names, colors, receive, mailboxes)) =
            crate::strict::<(u16, Circle, Names, Colors, Receive, Mailboxes)>(bytes)
        {
            if format != FORMAT_WITHOUT_NOTES {
                return Err(CryptoError::Malformed);
            }
            (circle.names, circle.colors, circle.receive, circle.mailboxes) = (names, colors, receive, mailboxes);
            circle
        } else if let Some((format, mut circle, names, colors, receive)) = crate::strict::<(u16, Circle, Names, Colors, Receive)>(bytes) {
            if format != FORMAT_WITHOUT_MAILBOXES {
                return Err(CryptoError::Malformed);
            }
            (circle.names, circle.colors, circle.receive) = (names, colors, receive);
            circle
        } else if let Some((format, mut circle, names, colors)) = crate::strict::<(u16, Circle, Names, Colors)>(bytes) {
            if format != FORMAT_WITHOUT_RECEIVE {
                return Err(CryptoError::Malformed);
            }
            (circle.names, circle.colors) = (names, colors);
            circle
        } else if let Some((format, mut circle, names)) = crate::strict::<(u16, Circle, Names)>(bytes) {
            if format != FORMAT_WITHOUT_COLORS {
                return Err(CryptoError::Malformed);
            }
            circle.names = names;
            circle
        } else {
            match crate::strict::<(u16, Circle)>(bytes) {
                Some((FORMAT_WITHOUT_NAMES, circle)) => circle,
                _ => return Err(CryptoError::Malformed),
            }
        };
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

    #[doc(hidden)]
    pub fn removed_count(&self) -> usize {
        self.removed.len()
    }

    pub fn moved_to(&self, person: &PersonId) -> Option<PersonId> {
        self.moved.get(person).copied()
    }

    pub(crate) fn rollover_from(&self, person: &PersonId) -> Option<(Rollover, DeviceList)> {
        self.rolled.get(person).cloned()
    }

    fn keep_rollover(&mut self, statement: &Rollover, list: &DeviceList) {
        self.rolled.entry(statement.from()).or_insert_with(|| (statement.clone(), list.clone()));
    }

    pub(crate) fn add(&mut self, name: String, list: DeviceList, mine: Keyed, finding: Option<Keyed>, half: Option<Keyed>) {
        let stamp = Stamp::after(crate::now(), self.removed.get(&list.person()).copied());
        let finding = finding.filter(|f| f.version <= list.version());
        let half = half.filter(|h| h.version <= list.version());
        let person = list.person();
        self.friends.insert(person, Friend::new(name, list, finding, mine, half, stamp));
        self.revision += 1;
    }

    pub(crate) fn half(&self) -> Keyed {
        Keyed::fresh(self.own)
    }

    pub(crate) fn pair(&self, person: &PersonId) -> Option<[u8; 32]> {
        let friend = self.friends.get(person)?;
        Some(pair_of(&self.me?, &friend.mine, person, friend.theirs.as_ref()?))
    }

    pub(crate) fn pairs(&self) -> impl Iterator<Item = (PersonId, [u8; 32])> + '_ {
        self.friends.keys().filter_map(|person| Some((*person, self.pair(person)?)))
    }

    pub(crate) fn rotate_finding(&mut self) {
        self.finding = self.finding.next(self.own);
        self.revision += 1;
    }

    pub(crate) fn rekey(&mut self) {
        self.finding = self.finding.next(self.own);
        let own = self.own;
        for friend in self.friends.values_mut() {
            friend.mine = friend.mine.next(own);
        }
        self.revision += 1;
    }

    pub(crate) fn forget_halves(&mut self) {
        for friend in self.friends.values_mut() {
            (friend.theirs, friend.finding) = (None, None);
        }
        self.revision += 1;
    }

    pub(crate) fn fresh_keys(&mut self) {
        self.finding = Keyed::fresh(self.own);
        let own = self.own;
        for friend in self.friends.values_mut() {
            (friend.mine, friend.theirs, friend.finding) = (Keyed::fresh(own), None, None);
        }
        self.revision += 1;
    }

    pub(crate) fn keys_for(&self, person: &PersonId) -> Option<(Keyed, Keyed)> {
        Some((self.finding, self.friends.get(person)?.mine))
    }

    pub(crate) fn learn_keys(&mut self, person: &PersonId, finding: Keyed, half: Keyed) -> bool {
        let Some(friend) = self.friends.get_mut(person) else { return false };
        let verified = friend.list.version();
        let mut changed = false;
        let mut known = friend.finding.unwrap_or(Keyed { version: 0, count: 0, secret: [0; 32] });
        if Keyed::take(&mut known, finding, verified) {
            friend.finding = Some(known);
            changed = true;
        }
        let mut theirs = friend.theirs.unwrap_or(Keyed { version: 0, count: 0, secret: [0; 32] });
        if Keyed::take(&mut theirs, half, verified) {
            friend.theirs = Some(theirs);
            changed = true;
        }
        if changed {
            self.revision += 1;
        }
        changed
    }

    fn forget(&mut self, person: &PersonId) -> Option<Friend> {
        let friend = self.friends.remove(person)?;
        self.welcomes.remove(person);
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
        self.forget_notes(person);
        if self.farewells.len() >= MAX_FAREWELLS {
            self.farewells.pop_first();
        }
        self.farewells.insert(*person, friend.list.clone());
        let stamp = Stamp::after(crate::now(), Some(friend.stamp.max(self.removed.get(person).copied().unwrap_or(friend.stamp))));
        self.removed.insert(*person, stamp);
        true
    }

    pub(crate) fn farewells(&self) -> Vec<DeviceList> {
        self.farewells.values().cloned().collect()
    }

    pub(crate) fn owes_farewell(&self, person: &PersonId) -> bool {
        self.farewells.contains_key(person)
    }

    pub(crate) fn said_farewell(&mut self, person: &PersonId) -> bool {
        self.farewells.remove(person).is_some()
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
        friend.list = presented.clone();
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
}

impl Drop for Circle {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.finding.secret.zeroize();
        for ticket in &mut self.tickets {
            ticket.secret.zeroize();
        }
        for friend in self.friends.values_mut() {
            friend.mine.secret.zeroize();
            if let Some(theirs) = &mut friend.theirs {
                theirs.secret.zeroize();
            }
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
