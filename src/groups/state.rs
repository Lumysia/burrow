use std::collections::{BTreeMap, BTreeSet};

use iroh::EndpointId;
use p2panda_encryption::data_scheme::{GroupSecretId, SecretBundle, decrypt_data, encrypt_data};
use serde::{Deserialize, Serialize};

use super::core::{Changed, Core, Outcome, Source, group_id};
use super::entry::{Body, Change, Content, Data, Entry, Op, Payload, Person, VERSION};
use super::keys::GroupKeys;
use super::sync::DataFeed;
use super::{DataId, DeviceId, GroupId, KEEP, MAX_PAYLOAD, OpId, ROTATE_AFTER, Role};
use crate::identity::{Device, DeviceList, PersonId};

pub const MAX_PENDING: usize = 4096;

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum GroupError {
    #[error("not a member of this group")]
    NotMember,
    #[error("the group does not allow this")]
    NotAllowed,
    #[error("a person in this change has no device keys")]
    MissingKeys,
    #[error("too long")]
    TooLong,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    Joined,
    Left,
    Member { person: PersonId, role: Option<Role> },
    Devices { person: PersonId },
    Data { id: DataId, author: PersonId, sent: u64, payload: Payload },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Member {
    pub person: PersonId,
    pub role: Role,
    pub devices: Vec<EndpointId>,
}

#[derive(Default)]
pub struct Received {
    pub events: Vec<Event>,
    pub fresh: Vec<Entry>,
}

#[derive(Serialize, Deserialize)]
pub struct Group {
    pub(crate) core: Core,
    person: PersonId,
    device: EndpointId,
    pub(crate) ops: BTreeMap<OpId, Entry>,
    pub(crate) data: BTreeMap<DataId, Entry>,
    opened: BTreeSet<DataId>,
    pub(crate) data_feeds: BTreeMap<DeviceId, DataFeed>,
    next_seq: u64,
    next_number: u64,
    left: bool,
    name: Option<(u64, DataId, String)>,
    blobs: BTreeMap<[u8; 32], u64>,
}

impl Group {
    pub fn create(
        device: &Device,
        keys: &GroupKeys,
        me: Person,
        others: Vec<(Person, Role)>,
        name: &str,
        now: u64,
    ) -> Result<(Self, Vec<Entry>), GroupError> {
        let nonce: [u8; 16] = crate::suite::random();
        let id = group_id(&device.endpoint(), &nonce);
        let person = me.list.person();
        let mut group = Self::empty(id, person, device.endpoint(), keys);
        let mut members = vec![(me, Role::Admin)];
        members.extend(others);
        let devices: BTreeSet<DeviceId> = members.iter().flat_map(|(person, _)| devices_of(&person.list)).collect();
        let mut entries = vec![group.author(device, keys, Change::Create { nonce, members }, Plan::Rotate(devices), now)?];
        let (_, info) = group.send(device, keys, &Payload::Info { name: name.to_string() }, now)?;
        entries.extend(info);
        Ok((group, entries))
    }

    pub fn join(first: &Entry, person: PersonId, device: EndpointId, keys: &GroupKeys) -> Option<Self> {
        let Some(Change::Create { nonce, .. }) = first.op().map(|op| &op.change) else { return None };
        let id = group_id(&first.device(), nonce);
        (id == first.group()).then(|| Self::empty(id, person, device, keys))
    }

    fn empty(id: GroupId, person: PersonId, device: EndpointId, keys: &GroupKeys) -> Self {
        Self {
            core: Core::new(id, device.into(), keys),
            person,
            device,
            ops: BTreeMap::new(),
            data: BTreeMap::new(),
            opened: BTreeSet::new(),
            data_feeds: BTreeMap::new(),
            next_seq: 1,
            next_number: 1,
            left: false,
            name: None,
            blobs: BTreeMap::new(),
        }
    }

    pub fn id(&self) -> GroupId {
        self.core.group
    }

    pub fn name(&self) -> Option<&str> {
        self.name.as_ref().map(|(_, _, name)| name.as_str())
    }

    pub fn is_member(&self) -> bool {
        self.core.welcomed && !self.left
    }

    pub fn has_left(&self) -> bool {
        self.left
    }

    pub fn members(&self) -> Vec<Member> {
        self.core
            .roles()
            .into_iter()
            .map(|(person, role)| Member {
                person,
                role,
                devices: self
                    .core
                    .people
                    .get(&person)
                    .map(|list| list.devices().iter().map(|entry| entry.device.endpoint).collect())
                    .unwrap_or_default(),
            })
            .collect()
    }

    pub fn role(&self, person: &PersonId) -> Option<Role> {
        self.core.roles().get(person).copied()
    }

    pub fn list(&self, person: &PersonId) -> Option<&DeviceList> {
        self.core.people.get(person)
    }

    pub fn devices(&self) -> Vec<EndpointId> {
        self.core
            .roles()
            .keys()
            .filter_map(|person| self.core.people.get(person))
            .flat_map(|list| list.devices().iter().map(|entry| entry.device.endpoint))
            .collect()
    }

    pub fn add(&mut self, device: &Device, keys: &GroupKeys, person: Person, role: Role, now: u64) -> Result<Vec<Entry>, GroupError> {
        let mine = self.my_role()?;
        if !(mine.may_manage() || (mine.may_add() && role <= Role::Member)) {
            return Err(GroupError::NotAllowed);
        }
        let added = devices_of(&person.list);
        let mut devices = self.core.devices();
        devices.extend(added.iter().copied());
        self.author_all(device, keys, Change::Add { person, role }, Plan::Welcome(added, devices), now)
    }

    pub fn remove(&mut self, device: &Device, keys: &GroupKeys, person: PersonId, now: u64) -> Result<Vec<Entry>, GroupError> {
        if person == self.person {
            self.my_role()?;
            return self.author_all(device, keys, Change::Remove { person }, Plan::Keep, now);
        }
        if !self.my_role()?.may_manage() {
            return Err(GroupError::NotAllowed);
        }
        let gone: BTreeSet<DeviceId> = self.core.people.get(&person).map(devices_of).unwrap_or_default().into_iter().collect();
        let devices = self.core.devices().difference(&gone).copied().collect();
        self.author_all(device, keys, Change::Remove { person }, Plan::Rotate(devices), now)
    }

    pub fn set_role(
        &mut self,
        device: &Device,
        keys: &GroupKeys,
        person: PersonId,
        role: Role,
        now: u64,
    ) -> Result<Vec<Entry>, GroupError> {
        if !self.my_role()?.may_manage() {
            return Err(GroupError::NotAllowed);
        }
        self.author_all(device, keys, Change::Role { person, role }, Plan::Keep, now)
    }

    pub fn update_devices(&mut self, device: &Device, keys: &GroupKeys, me: Person, now: u64) -> Result<Vec<Entry>, GroupError> {
        self.my_role()?;
        let known = self.core.people.get(&self.person).ok_or(GroupError::NotMember)?;
        if me.list.person() != self.person || me.list.version() <= known.version() {
            return Ok(Vec::new());
        }
        let old: BTreeSet<DeviceId> = devices_of(known).into_iter().collect();
        let new: BTreeSet<DeviceId> = devices_of(&me.list).into_iter().collect();
        let added: Vec<DeviceId> = new.difference(&old).copied().collect();
        let devices: BTreeSet<DeviceId> = self.core.devices().difference(&old).chain(new.iter()).copied().collect();
        let plan = if old.difference(&new).next().is_some() { Plan::WelcomeRotate(added, devices) } else { Plan::Welcome(added, devices) };
        self.author_all(device, keys, Change::Devices { person: me }, plan, now)
    }

    pub fn refresh_prekey(&mut self, device: &Device, keys: &GroupKeys, now: u64) -> Result<Vec<Entry>, GroupError> {
        self.my_role()?;
        let bundle = keys.bundle();
        if self.core.published(&self.device.into()).is_some_and(|published| published == bundle) {
            return Ok(Vec::new());
        }
        self.author_all(device, keys, Change::Prekey { bundle }, Plan::Keep, now)
    }

    pub fn send(&mut self, device: &Device, keys: &GroupKeys, payload: &Payload, now: u64) -> Result<(DataId, Vec<Entry>), GroupError> {
        if !self.my_role()?.may_post() {
            return Err(GroupError::NotAllowed);
        }
        let plaintext = postcard::to_stdvec(payload).expect("encodes");
        if plaintext.len() > MAX_PAYLOAD {
            return Err(GroupError::TooLong);
        }
        let mut entries = Vec::new();
        let secret = match self.sending_secret(now) {
            Some(secret) => secret,
            None => {
                let devices = self.core.devices();
                entries.push(self.author(device, keys, Change::Rotate, Plan::Rotate(devices), now)?);
                self.sending_secret(now).ok_or(GroupError::NotMember)?
            }
        };
        let group_secret = self.core.secrets.get(&secret).ok_or(GroupError::NotMember)?;
        let nonce: [u8; 24] = crate::suite::random();
        let ciphertext = encrypt_data(&plaintext, group_secret, nonce).expect("a group secret encrypts");
        let number = self.next_number;
        let data = Data { number, after: self.next_seq - 1, secret, nonce, ciphertext };
        let entry = Entry::sign(device, self.body(Content::Data(data), now));
        let id = entry.data_id().expect("data");
        self.next_number += 1;
        self.store_data(entry.clone());
        self.opened.insert(id);
        self.take_payload(id, now, payload);
        entries.push(entry);
        Ok((id, entries))
    }

    pub fn recent_secrets(&self, count: usize) -> Vec<[u8; 32]> {
        let mut held: Vec<_> =
            self.core.epochs.iter().filter_map(|(id, epoch)| Some((epoch.order?, *self.core.secrets.get(id)?.as_bytes()))).collect();
        held.sort_by_key(|held| std::cmp::Reverse(held.0));
        held.into_iter().take(count).map(|(_, secret)| secret).collect()
    }

    fn my_role(&self) -> Result<Role, GroupError> {
        if !self.is_member() {
            return Err(GroupError::NotMember);
        }
        self.role(&self.person).ok_or(GroupError::NotMember)
    }

    fn sending_secret(&self, now: u64) -> Option<GroupSecretId> {
        let devices = self.core.devices();
        let (secret, _) = self
            .core
            .epochs
            .iter()
            .filter(|(secret, epoch)| epoch.order.is_some() && epoch.devices == devices && self.core.secrets.get(secret).is_some())
            .max_by_key(|(_, epoch)| epoch.order)?;
        let made = self.core.secrets.get(secret)?.timestamp();
        (made + ROTATE_AFTER > now).then_some(*secret)
    }

    fn body(&self, content: Content, now: u64) -> Body {
        Body { version: VERSION, group: self.id(), author: self.person, device: self.device, sent: now, deps: self.core.heads(), content }
    }

    fn author_all(&mut self, device: &Device, keys: &GroupKeys, change: Change, plan: Plan, now: u64) -> Result<Vec<Entry>, GroupError> {
        Ok(vec![self.author(device, keys, change, plan, now)?])
    }

    fn author(&mut self, device: &Device, keys: &GroupKeys, change: Change, plan: Plan, now: u64) -> Result<Entry, GroupError> {
        let mut core = self.core.clone();
        core.use_keys(keys);
        match &change {
            Change::Create { members, .. } => {
                for (person, _) in members {
                    core.take_bundles(person).ok_or(GroupError::MissingKeys)?;
                }
            }
            Change::Add { person, .. } | Change::Devices { person } => core.take_bundles(person).ok_or(GroupError::MissingKeys)?,
            _ => {}
        }
        let (secret, shared, direct) = match plan {
            Plan::Keep => (None, Vec::new(), Vec::new()),
            Plan::Rotate(devices) => {
                let (secret, direct) = core.rotate(&devices).ok_or(GroupError::MissingKeys)?;
                (Some(secret), Vec::new(), direct)
            }
            Plan::Welcome(added, devices) => {
                let (shared, direct) = core.welcome(&added, &devices).ok_or(GroupError::MissingKeys)?;
                (None, shared, direct)
            }
            Plan::WelcomeRotate(added, devices) => {
                let (shared, mut direct) = core.welcome(&added, &devices).ok_or(GroupError::MissingKeys)?;
                let (secret, rotated) = core.rotate(&devices).ok_or(GroupError::MissingKeys)?;
                direct.extend(rotated);
                (Some(secret), shared, direct)
            }
        };
        let op = Op { seq: self.next_seq, change, secret: secret.as_ref().map(|secret| secret.id()), shared, direct };
        let mut body = self.body(Content::Op(Box::new(op)), now);
        if matches!(body.content, Content::Op(ref op) if matches!(op.change, Change::Create { .. })) {
            body.deps.clear();
        }
        let entry = Entry::sign(device, body);
        match core.apply(&entry, Source::Local(secret)) {
            Outcome::Accepted(_) => {}
            _ => return Err(GroupError::NotAllowed),
        }
        self.core = core;
        self.next_seq += 1;
        self.ops.insert(entry.op_id().expect("an op"), entry.clone());
        Ok(entry)
    }

    pub fn receive(&mut self, entries: Vec<Entry>, keys: &GroupKeys, now: u64) -> Received {
        let mut received = Received::default();
        for entry in entries {
            if entry.group() != self.id() {
                continue;
            }
            match entry.content() {
                Content::Op(_) => {
                    let id = entry.op_id().expect("an op");
                    if self.ops.contains_key(&id) || self.ops.len() - self.core_applied() >= MAX_PENDING {
                        continue;
                    }
                    self.ops.insert(id, entry.clone());
                    received.fresh.push(entry);
                }
                Content::Data(_) => {
                    if self.store_data(entry.clone()) {
                        received.fresh.push(entry);
                    }
                }
            }
        }
        self.settle(keys, now, &mut received);
        received
    }

    fn core_applied(&self) -> usize {
        self.ops.keys().filter(|id| self.core.has(id)).count()
    }

    fn settle(&mut self, keys: &GroupKeys, now: u64, received: &mut Received) {
        self.core.use_keys(keys);
        loop {
            let pending: Vec<OpId> = self.ops.keys().filter(|id| !self.core.has(id)).copied().collect();
            let mut progress = false;
            for id in pending {
                let entry = self.ops[&id].clone();
                match self.core.apply(&entry, Source::Remote) {
                    Outcome::Wait => {}
                    Outcome::Forged => {
                        self.ops.remove(&id);
                        received.fresh.retain(|fresh| fresh != &entry);
                    }
                    Outcome::Refused => progress = true,
                    Outcome::Accepted(changes) => {
                        progress = true;
                        received.events.extend(changes.into_iter().map(|change| match change {
                            Changed::Welcomed => Event::Joined,
                            Changed::Role { person, role } => Event::Member { person, role },
                            Changed::Devices { person } => Event::Devices { person },
                        }));
                    }
                }
            }
            if !progress {
                break;
            }
        }
        let mut waiting: Vec<(u64, DataId)> =
            self.data.iter().filter(|(id, _)| !self.opened.contains(id)).map(|(id, entry)| (entry.sent(), *id)).collect();
        waiting.sort();
        for (_, id) in waiting {
            let entry = self.data[&id].clone();
            match self.open(&entry) {
                Opening::Wait => {}
                Opening::Forged => {
                    self.data.remove(&id);
                    self.data_feeds.entry(id.device).or_default().lose(id.number);
                    received.fresh.retain(|fresh| fresh != &entry);
                }
                Opening::Refused => {
                    self.opened.insert(id);
                }
                Opening::Opened(payload) => {
                    self.opened.insert(id);
                    self.take_payload(id, entry.sent(), &payload);
                    received.events.push(Event::Data { id, author: entry.author(), sent: entry.sent(), payload });
                }
            }
        }
        if self.core.welcomed && !self.left && !self.core.is_member() {
            self.left = true;
            received.events.push(Event::Left);
        }
        self.prune(now);
    }

    fn open(&self, entry: &Entry) -> Opening {
        let Content::Data(data) = entry.content() else { return Opening::Refused };
        let device = DeviceId::from(entry.device());
        if self.core.feeds.get(&device).copied().unwrap_or(0) < data.after || !entry.body.deps.iter().all(|dep| self.core.has(dep)) {
            return Opening::Wait;
        }
        let Some(key) = self.core.signer(entry) else {
            return if self.core.gone.contains(&device) { Opening::Refused } else { Opening::Wait };
        };
        if entry.verify(&key).is_err() {
            return Opening::Forged;
        }
        if !self.core.role_at(&entry.body.deps, &entry.author()).is_some_and(Role::may_post) {
            return Opening::Refused;
        }
        let Some(secret) = self.core.secrets.get(&data.secret) else { return Opening::Wait };
        let Ok(plaintext) = decrypt_data(&data.ciphertext, secret, data.nonce) else { return Opening::Refused };
        match crate::strict::<Payload>(&plaintext) {
            Some(payload) => Opening::Opened(payload),
            None => Opening::Refused,
        }
    }

    pub fn blobs(&self) -> impl Iterator<Item = &[u8; 32]> {
        self.blobs.keys()
    }

    fn take_payload(&mut self, id: DataId, sent: u64, payload: &Payload) {
        if let Payload::Message { attachments, .. } | Payload::Post { attachments, .. } = payload {
            for attachment in attachments {
                if let Ok(hash) = <[u8; 32]>::try_from(attachment.hash.as_slice()) {
                    self.blobs.insert(hash, sent);
                }
            }
        }
        if let Payload::Info { name } = payload
            && self.name.as_ref().is_none_or(|(at, known, _)| (*at, *known) < (sent, id))
        {
            self.name = Some((sent, id, name.clone()));
        }
    }

    fn store_data(&mut self, entry: Entry) -> bool {
        let Some(id) = entry.data_id() else { return false };
        let feed = self.data_feeds.entry(id.device).or_default();
        if self.data.contains_key(&id) || !feed.take(id.number) {
            return false;
        }
        self.data.insert(id, entry);
        true
    }

    fn prune(&mut self, now: u64) {
        let old: Vec<DataId> = self.data.iter().filter(|(_, entry)| entry.sent() + KEEP < now).map(|(id, _)| *id).collect();
        for id in old {
            self.data.remove(&id);
            self.opened.remove(&id);
            self.data_feeds.entry(id.device).or_default().expire(id.number);
        }
        self.blobs.retain(|_, sent| *sent + KEEP >= now);
        let keep = self.sending_secret(now);
        let stale: Vec<GroupSecretId> = self
            .core
            .secrets
            .secrets()
            .filter(|secret| secret.timestamp() + KEEP < now && Some(secret.id()) != keep)
            .map(|secret| secret.id())
            .collect();
        for secret in stale {
            self.core.secrets = SecretBundle::remove(self.core.secrets.clone(), &secret).0;
        }
    }
}

enum Plan {
    Keep,
    Rotate(BTreeSet<DeviceId>),
    Welcome(Vec<DeviceId>, BTreeSet<DeviceId>),
    WelcomeRotate(Vec<DeviceId>, BTreeSet<DeviceId>),
}

enum Opening {
    Wait,
    Forged,
    Refused,
    Opened(Payload),
}

fn devices_of(list: &DeviceList) -> Vec<DeviceId> {
    list.devices().iter().map(|entry| DeviceId::from(entry.device.endpoint)).collect()
}
