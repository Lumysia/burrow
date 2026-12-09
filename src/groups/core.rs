use std::collections::{BTreeMap, BTreeSet, HashSet};

use iroh::EndpointId;
use p2panda_auth::Access;
use p2panda_auth::group::resolver::StrongRemove;
use p2panda_auth::group::{GroupAction, GroupCrdt, GroupCrdtState, GroupMember};
use p2panda_auth::traits::Operation;
use p2panda_encryption::data_scheme::dcgka::{ControlMessage, GroupSecretOutput, ProcessInput};
use p2panda_encryption::data_scheme::{DirectMessageContent, GroupSecret, GroupSecretId, SecretBundle, SecretBundleState};
use p2panda_encryption::key_bundle::LongTermKeyBundle;
use p2panda_encryption::key_registry::KeyRegistry;
use p2panda_encryption::traits::KeyBundle;
use p2panda_encryption::traits::PreKeyRegistry;
use serde::{Deserialize, Serialize};

use super::entry::{Change, Direct, Entry, Person};
use super::keys::{Dcgka, DcgkaState, GroupKeys, Members, identity_key, rng};
use super::seats::Cut;
use super::{Actor, DeviceId, GroupId, MAX_PEOPLE, MayAdd, OpId, Role, suite};
use crate::identity::{DeviceList, PersonId, SKEW};
use crate::suite::{VerifyingKey, derive};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct AuthOp {
    id: OpId,
    author: Actor,
    deps: Vec<OpId>,
    group: Actor,
    action: GroupAction<Actor, MayAdd>,
}

impl Operation<Actor, OpId, MayAdd> for AuthOp {
    fn id(&self) -> OpId {
        self.id
    }

    fn author(&self) -> Actor {
        self.author
    }

    fn dependencies(&self) -> Vec<OpId> {
        self.deps.clone()
    }

    fn group_id(&self) -> Actor {
        self.group
    }

    fn action(&self) -> GroupAction<Actor, MayAdd> {
        self.action.clone()
    }
}

type Auth = GroupCrdt<Actor, OpId, AuthOp, MayAdd, StrongRemove<Actor, OpId, AuthOp, MayAdd>>;
type AuthState = GroupCrdtState<Actor, OpId, AuthOp, MayAdd>;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(crate) struct Epoch {
    pub order: Option<(u64, OpId)>,
    pub devices: BTreeSet<DeviceId>,
}

pub(crate) enum Source {
    Remote,
    Local(Option<GroupSecret>),
}

pub(crate) enum Outcome {
    Wait,
    Forged,
    Refused,
    Accepted(Vec<Changed>),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Changed {
    Role { seat: PersonId, role: Option<Role> },
    Devices { seat: PersonId },
    Emptied { seat: PersonId },
    Welcomed,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct Core {
    pub group: GroupId,
    pub me: DeviceId,
    auth: AuthState,
    pub people: BTreeMap<PersonId, DeviceList>,
    pub moves: BTreeMap<PersonId, Vec<PersonId>>,
    pub cuts: BTreeMap<OpId, Cut>,
    pub auth_ops: BTreeSet<OpId>,
    pub gone: BTreeSet<DeviceId>,
    #[serde(with = "super::keys::without_keys")]
    dcgka: DcgkaState,
    pub secrets: SecretBundleState,
    pub epochs: BTreeMap<GroupSecretId, Epoch>,
    pub feeds: BTreeMap<DeviceId, u64>,
    clocks: BTreeMap<OpId, u64>,
    pub welcomed: bool,
}

pub(crate) fn group_id(device: &EndpointId, nonce: &[u8; 16]) -> GroupId {
    GroupId(derive(suite(), "group", &[device.as_bytes(), nonce]))
}

impl Core {
    pub fn new(group: GroupId, me: DeviceId, keys: &GroupKeys) -> Self {
        Self {
            group,
            me,
            auth: Auth::init(),
            people: BTreeMap::new(),
            moves: BTreeMap::new(),
            cuts: BTreeMap::new(),
            auth_ops: BTreeSet::new(),
            gone: BTreeSet::new(),
            dcgka: Dcgka::init(me, keys.manager(), KeyRegistry::init(), Members::default()),
            secrets: SecretBundle::init(),
            epochs: BTreeMap::new(),
            feeds: BTreeMap::new(),
            clocks: BTreeMap::new(),
            welcomed: false,
        }
    }

    fn actor(&self) -> Actor {
        Actor::group(self.group)
    }

    pub fn heads(&self) -> Vec<OpId> {
        let mut heads = self.auth.heads(&[self.actor()]);
        heads.sort();
        heads
    }

    pub fn has(&self, op: &OpId) -> bool {
        self.clocks.contains_key(op)
    }

    pub fn clock(&self, op: &OpId) -> Option<u64> {
        self.clocks.get(op).copied()
    }

    pub fn names_auth_only(&self, deps: &[OpId]) -> bool {
        deps.iter().all(|dep| self.auth_ops.contains(dep))
    }

    pub fn seats(&self) -> BTreeMap<PersonId, Role> {
        let mut roles = self.roles();
        roles.retain(|seat, _| self.people.contains_key(seat));
        roles
    }

    pub fn roles(&self) -> BTreeMap<PersonId, Role> {
        roles(self.auth.members(self.actor()))
    }

    fn roles_at(&self, deps: &[OpId]) -> Option<BTreeMap<PersonId, Role>> {
        let heads: HashSet<OpId> = deps.iter().copied().collect();
        Auth::members_at(&self.auth, heads, self.actor()).ok().map(roles)
    }

    pub fn role_at(&self, deps: &[OpId], person: &PersonId) -> Option<Role> {
        self.roles_at(deps)?.get(person).copied()
    }

    pub fn devices(&self) -> BTreeSet<DeviceId> {
        self.roles()
            .keys()
            .filter_map(|person| self.people.get(person))
            .flat_map(|list| list.devices().iter().map(|entry| DeviceId::from(entry.device.endpoint)))
            .filter(|device| self.published(device).is_some())
            .collect()
    }

    pub fn is_member(&self) -> bool {
        self.devices().contains(&self.me)
    }

    pub fn signer(&self, entry: &Entry) -> Option<VerifyingKey> {
        let device = entry.device();
        let listed = |list: &DeviceList| list.find(&device).map(|found| found.device.signing.clone());
        let author = entry.author();
        match entry.op().map(|op| &op.change) {
            Some(Change::Create { members, .. }) => {
                members.iter().find(|(person, _)| person.list.person() == author).and_then(|(person, _)| listed(&person.list))
            }
            Some(Change::Devices { person }) => {
                let own = self.people.get(&author).is_some_and(|known| known.person() == person.list.person());
                self.people.get(&author).and_then(listed).or_else(|| if own { listed(&person.list) } else { None })
            }
            Some(Change::Moved { seat, person, .. }) if *seat == author => {
                self.people.get(&author).and_then(listed).or_else(|| listed(&person.list))
            }
            _ => self.people.get(&author).and_then(listed),
        }
    }

    pub fn clock_after(&self, device: DeviceId, seq: u64, deps: &[OpId]) -> Option<u64> {
        let mut clock = 0;
        for dep in deps {
            clock = clock.max(*self.clocks.get(dep)?);
        }
        if seq > 1 {
            clock = clock.max(*self.clocks.get(&OpId { device, seq: seq - 1 })?);
        }
        Some(clock + 1)
    }

    pub fn ready(&self, entry: &Entry) -> bool {
        let Some(op) = entry.op() else { return false };
        let device = DeviceId::from(entry.device());
        self.feeds.get(&device).copied().unwrap_or(0) + 1 == op.seq
            && entry.body.deps.iter().all(|dep| self.has(dep))
            && (self.signer(entry).is_some() || self.gone.contains(&device))
            && match &op.change {
                Change::Moved { seat, chain, .. } => self.may_follow(seat, chain),
                _ => true,
            }
    }

    pub fn apply(&mut self, entry: &Entry, source: Source) -> Outcome {
        let Some(op) = entry.op() else { return Outcome::Refused };
        let device = DeviceId::from(entry.device());
        if entry.group() != self.group || !self.ready(entry) {
            return Outcome::Wait;
        }
        let id = OpId { device, seq: op.seq };
        let Some(key) = self.signer(entry) else {
            self.settle(id, &entry.body.deps);
            return Outcome::Refused;
        };
        if entry.verify(&key).is_err() {
            return Outcome::Forged;
        }
        let before = self.roles();
        let devices_before = self.devices();
        let checked = self.check(entry);
        let accepted = checked.is_some();
        let mut next = checked.unwrap_or_else(|| self.clone());
        let mut changed = Vec::new();
        match source {
            Source::Remote => {
                for direct in op.direct.iter().filter(|direct| direct.recipient == self.me) {
                    let fresh = |secret: &GroupSecret| secret.timestamp() <= entry.sent().saturating_add(SKEW);
                    match next.take_direct(device, id, direct) {
                        Some(GroupSecretOutput::Secret(secret)) if fresh(&secret) => {
                            next.secrets = SecretBundle::insert(next.secrets, secret)
                        }
                        Some(GroupSecretOutput::Bundle(bundle)) => {
                            for secret in bundle.secrets().filter(|secret| fresh(secret)) {
                                next.secrets = SecretBundle::insert(next.secrets, secret.clone());
                            }
                            if accepted && !next.welcomed {
                                next.welcomed = true;
                                changed.push(Changed::Welcomed);
                            }
                        }
                        Some(_) | None => {}
                    }
                }
                if accepted && !next.welcomed && op.secret.is_some_and(|secret| next.secrets.get(&secret).is_some()) {
                    next.welcomed = true;
                    changed.push(Changed::Welcomed);
                }
            }
            Source::Local(secret) => {
                if let Some(secret) = secret {
                    next.secrets = SecretBundle::insert(next.secrets, secret);
                }
                next.welcomed = true;
            }
        }
        let clock = next.settle(id, &entry.body.deps);
        if !accepted {
            *self = next;
            return Outcome::Refused;
        }
        if let Some(secret) = op.secret {
            let epoch = next.epochs.entry(secret).or_default();
            epoch.order = Some((clock, id));
            epoch.devices.insert(device);
            epoch.devices.extend(recipients(&op.direct, false));
        }
        let welcomed: Vec<DeviceId> = recipients(&op.direct, true).collect();
        for secret in &op.shared {
            next.epochs.entry(*secret).or_default().devices.extend(welcomed.iter().copied());
        }
        let after = next.roles();
        for person in before.keys().chain(after.keys()).collect::<BTreeSet<_>>() {
            if before.get(person) != after.get(person) {
                changed.push(Changed::Role { seat: *person, role: after.get(person).copied() });
            }
        }
        match &op.change {
            Change::Devices { person } if next.devices() != devices_before => {
                changed.push(Changed::Devices { seat: self.seat_of(&person.list.person()) })
            }
            Change::Moved { seat, .. } if self.people.contains_key(seat) && !next.people.contains_key(seat) => {
                changed.push(Changed::Emptied { seat: *seat })
            }
            Change::Moved { seat, .. } if next.devices() != devices_before => changed.push(Changed::Devices { seat: *seat }),
            _ => {}
        }
        *self = next;
        Outcome::Accepted(changed)
    }

    fn settle(&mut self, id: OpId, deps: &[OpId]) -> u64 {
        let clock = self.clock_after(id.device, id.seq, deps).unwrap_or(0);
        self.clocks.insert(id, clock);
        self.feeds.insert(id.device, id.seq);
        clock
    }

    fn check(&self, entry: &Entry) -> Option<Self> {
        let op = entry.op()?;
        let author = entry.author();
        if !self.names_auth_only(&entry.body.deps) {
            return None;
        }
        let mut next = self.clone();
        let mut cut = None;
        let action = match &op.change {
            Change::Create { nonce, members } => {
                if !self.clocks.is_empty()
                    || group_id(&entry.device(), nonce) != self.group
                    || members.len() > MAX_PEOPLE
                    || !members.iter().any(|(person, role)| person.list.person() == author && *role == Role::Admin)
                {
                    return None;
                }
                let mut seen = BTreeSet::new();
                for (person, _) in members {
                    if !seen.insert(person.list.person()) {
                        return None;
                    }
                    next.take_person(person)?;
                }
                GroupAction::Create {
                    initial_members: members
                        .iter()
                        .map(|(person, role)| (GroupMember::Individual(Actor::person(person.list.person())), role.access()))
                        .collect(),
                }
            }
            Change::Add { person, role } => {
                if self.seats().len() >= MAX_PEOPLE {
                    return None;
                }
                next.take_person(person)?;
                GroupAction::Add { member: GroupMember::Individual(Actor::person(person.list.person())), access: role.access() }
            }
            Change::Remove { person, seen } => {
                cut = Some(Cut::new(*person, seen)?);
                GroupAction::Remove { member: GroupMember::Individual(Actor::person(*person)) }
            }
            Change::Role { person, role, seen } => {
                let current = self.role_at(&entry.body.deps, person)?;
                if !role.may_post() {
                    cut = Some(Cut::new(*person, seen)?);
                }
                let member = GroupMember::Individual(Actor::person(*person));
                if role.access().level >= current.access().level {
                    GroupAction::Promote { member, access: role.access() }
                } else {
                    GroupAction::Demote { member, access: role.access() }
                }
            }
            Change::Devices { person } => {
                let seat = self.seat_of(&person.list.person());
                let known = self.people.get(&seat)?;
                if person.list.person() != known.person() || person.list.version() < known.version() {
                    return None;
                }
                self.role_at(&entry.body.deps, &author)?;
                self.role_at(&entry.body.deps, &seat)?;
                let dropped: Vec<DeviceId> = known
                    .devices()
                    .iter()
                    .filter(|old| person.list.find(&old.device.endpoint).is_none())
                    .map(|old| DeviceId::from(old.device.endpoint))
                    .collect();
                if person.list.version() == known.version() && person.bundles.is_empty() {
                    return None;
                }
                next.take_list(seat, person)?;
                next.gone.extend(dropped);
                return Some(next);
            }
            Change::Prekey { bundle } => {
                self.role_at(&entry.body.deps, &author)?;
                let signer = self.people.get(&author)?.find(&entry.device())?;
                if bundle.identity_key() != &identity_key(&signer.device) {
                    return None;
                }
                next.dcgka.pki = KeyRegistry::add_longterm_bundle(next.dcgka.pki, entry.device().into(), bundle.clone()).ok()?;
                return Some(next);
            }
            Change::Rotate => {
                self.role_at(&entry.body.deps, &author)?;
                return Some(next);
            }
            Change::Moved { seat, chain, person } => {
                self.role_at(&entry.body.deps, &author)?;
                self.role_at(&entry.body.deps, seat)?;
                next.follow(*seat, chain, person)?;
                return Some(next);
            }
        };
        let auth = AuthOp { id: entry.op_id()?, author: Actor::person(author), deps: entry.body.deps.clone(), group: self.actor(), action };
        next.auth = Auth::process(next.auth, &auth).ok()?;
        if let Some(cut) = cut {
            next.cuts.insert(auth.id, cut);
        }
        next.auth_ops.insert(auth.id);
        Some(next)
    }

    pub fn take_person(&mut self, person: &Person) -> Option<()> {
        self.take_list(person.list.person(), person)
    }

    pub fn take_list(&mut self, seat: PersonId, person: &Person) -> Option<()> {
        self.take_bundles(person)?;
        let list = &person.list;
        match self.people.get(&seat) {
            Some(known) if known.person() != list.person() => return None,
            Some(known) if known.version() >= list.version() => {}
            _ => {
                self.people.insert(seat, list.clone());
            }
        }
        Some(())
    }

    pub fn take_bundles(&mut self, person: &Person) -> Option<()> {
        let list = &person.list;
        list.verify().ok()?;
        let mut pki = self.dcgka.pki.clone();
        for (endpoint, bundle) in &person.bundles {
            let entry = list.find(endpoint)?;
            if bundle.identity_key() != &identity_key(&entry.device) || bundle.verify().is_err() {
                return None;
            }
            pki = KeyRegistry::add_longterm_bundle(pki, entry.device.endpoint.into(), bundle.clone()).ok()?;
        }
        self.dcgka.pki = pki;
        Some(())
    }

    fn take_direct(&mut self, sender: DeviceId, seq: OpId, direct: &Direct) -> Option<GroupSecretOutput> {
        let control_message = match direct.content {
            DirectMessageContent::Welcome { .. } => ControlMessage::Add { added: self.me },
            DirectMessageContent::TwoParty { .. } => ControlMessage::Update,
        };
        let input = ProcessInput { seq, sender, control_message, direct_message: Some(direct.clone()) };
        let (dcgka, output) = Dcgka::process(self.dcgka.clone(), input).ok()?;
        self.dcgka = dcgka;
        Some(output)
    }

    pub fn use_keys(&mut self, keys: &GroupKeys) {
        self.dcgka.my_keys = keys.manager();
    }

    pub fn rotate(&mut self, devices: &BTreeSet<DeviceId>) -> Option<(GroupSecret, Vec<Direct>)> {
        let secret = SecretBundle::generate(&self.secrets, &rng()).ok()?;
        self.dcgka.dgm = Members(devices.iter().copied().collect());
        let (dcgka, output) = Dcgka::update(self.dcgka.clone(), &secret, &rng()).ok()?;
        self.dcgka = dcgka;
        Some((secret, output.direct_messages))
    }

    pub fn welcome(&mut self, added: &[DeviceId], devices: &BTreeSet<DeviceId>) -> Option<(Vec<GroupSecretId>, Vec<Direct>)> {
        self.dcgka.dgm = Members(devices.iter().copied().collect());
        let mut direct = Vec::new();
        for device in added {
            let (dcgka, output) = Dcgka::add(self.dcgka.clone(), *device, &self.secrets, &rng()).ok()?;
            self.dcgka = dcgka;
            direct.extend(output.direct_messages);
        }
        Some((self.secrets.ids().copied().collect(), direct))
    }

    pub fn published(&self, device: &DeviceId) -> Option<LongTermKeyBundle> {
        <KeyRegistry<DeviceId> as PreKeyRegistry<DeviceId, LongTermKeyBundle>>::key_bundle(self.dcgka.pki.clone(), device).ok()?.1
    }
}

fn recipients(direct: &[Direct], welcomes: bool) -> impl Iterator<Item = DeviceId> + '_ {
    direct
        .iter()
        .filter(move |direct| matches!(direct.content, DirectMessageContent::Welcome { .. }) == welcomes)
        .map(|direct| direct.recipient)
}

fn roles(members: Vec<(Actor, Access<MayAdd>)>) -> BTreeMap<PersonId, Role> {
    members.into_iter().filter_map(|(actor, access)| Some((actor.to_person(), Role::of(&access)?))).collect()
}
