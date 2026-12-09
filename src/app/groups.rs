use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use iroh::EndpointId;

use super::events::{BurrowEvent, entry};
use super::inbox::{InboxEntry, InboxEntryKind};
use super::storage::{StorageKind, Store, keys};
use super::{App, circle::person};
use crate::groups::{Bundle, DataId, Door, Entry, Group, GroupError, GroupId, GroupKeys, GroupWire, Have, Payload, Person, Role};
use crate::{Attachment, Device, Error, PersonId};

#[derive(Clone, Debug, uniffi::Record)]
pub struct GroupInfo {
    pub group: String,
    pub conversation: String,
    pub name: String,
    pub role: Option<Role>,
    pub members: u32,
    pub active: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct GroupMemberInfo {
    pub person: String,
    pub role: Role,
    pub devices: u32,
    pub friend: bool,
}

const QUIET: std::time::Duration = std::time::Duration::from_secs(120);

pub(crate) struct Groups {
    pub(super) keys: GroupKeys,
    pub(super) bundles: BTreeMap<EndpointId, Bundle>,
    pub(super) groups: BTreeMap<GroupId, Group>,
}

pub(crate) type Quiet = Arc<std::sync::Mutex<BTreeMap<EndpointId, std::time::Instant>>>;

impl Groups {
    pub(crate) async fn load(store: &Store, device: &Device) -> Result<Self, Error> {
        let unreadable = |what: &str| Error::Storage(format!("the saved {what} do not read"));
        let keys = match store.get(keys::GROUP_KEYS).await? {
            Some(bytes) => GroupKeys::from_bytes(device, &bytes).ok_or_else(|| unreadable("group keys"))?,
            None => {
                let fresh = GroupKeys::new(device);
                store.now(keys::GROUP_KEYS, fresh.to_bytes(), StorageKind::Secret).await?;
                fresh
            }
        };
        let bundles = match store.get(keys::GROUP_BUNDLES).await? {
            Some(bytes) => {
                crate::strict::<Vec<(EndpointId, Bundle)>>(&bytes).ok_or_else(|| unreadable("group bundles"))?.into_iter().collect()
            }
            None => BTreeMap::new(),
        };
        let mut groups = BTreeMap::new();
        if let Some(bytes) = store.get(keys::GROUP_INDEX).await? {
            let index: Vec<GroupId> = crate::strict(&bytes).ok_or_else(|| unreadable("groups"))?;
            for id in index {
                let bytes = store.get(&keys::group(&id.to_text())).await?.ok_or_else(|| unreadable("groups"))?;
                groups.insert(id, crate::strict::<Group>(&bytes).ok_or_else(|| unreadable("groups"))?);
            }
        }
        Ok(Self { keys, bundles, groups })
    }
}

const CONVERSATION: &str = "group-";

pub(crate) fn conversation(group: GroupId) -> String {
    format!("{CONVERSATION}{}", group.to_text())
}

pub(crate) fn is_group(conversation: &str) -> bool {
    conversation.starts_with(CONVERSATION)
}

pub(crate) fn group_id(text: &str) -> Result<GroupId, Error> {
    GroupId::from_text(text.trim().trim_start_matches(CONVERSATION)).ok_or_else(|| Error::Refused(format!("not a group: {text}")))
}

pub(crate) fn refused(error: GroupError) -> Error {
    Error::Refused(error.to_string())
}

pub(crate) fn data_id(id: DataId) -> Vec<u8> {
    [id.device.0.as_slice(), &id.number.to_be_bytes()].concat()
}

pub(crate) fn read_data_id(bytes: &[u8]) -> Result<DataId, Error> {
    let (device, number) = bytes.split_at_checked(32).ok_or_else(|| Error::Refused("not a group message id".into()))?;
    Ok(DataId {
        device: crate::groups::DeviceId(device.try_into().map_err(|_| Error::Refused("not a group message id".into()))?),
        number: u64::from_be_bytes(number.try_into().map_err(|_| Error::Refused("not a group message id".into()))?),
    })
}

pub(super) struct Outgoing {
    pub(super) to: Vec<EndpointId>,
    pub(super) wires: Vec<GroupWire>,
    pub(super) dial: bool,
}

impl App {
    pub(super) fn me_text(&self) -> String {
        self.node.person().map(|p| p.to_text()).unwrap_or_default()
    }

    fn info(&self, group: &Group) -> GroupInfo {
        let me = self.node.person();
        GroupInfo {
            group: group.id().to_text(),
            conversation: conversation(group.id()),
            name: group.name().unwrap_or_default().to_string(),
            role: me.and_then(|me| group.role(&me)),
            members: group.members().len() as u32,
            active: group.is_member(),
        }
    }

    pub async fn groups(&self) -> Vec<GroupInfo> {
        let groups = self.groups.lock().await;
        groups.groups.values().map(|group| self.info(group)).collect()
    }

    pub async fn group(&self, id: &str) -> Result<GroupInfo, Error> {
        let id = group_id(id)?;
        let groups = self.groups.lock().await;
        groups.groups.get(&id).map(|group| self.info(group)).ok_or_else(|| Error::Refused("no such group".into()))
    }

    pub async fn group_members(&self, id: &str) -> Result<Vec<GroupMemberInfo>, Error> {
        let id = group_id(id)?;
        let groups = self.groups.lock().await;
        let group = groups.groups.get(&id).ok_or_else(|| Error::Refused("no such group".into()))?;
        let circle = self.node.circle();
        Ok(group
            .members()
            .into_iter()
            .map(|member| GroupMemberInfo {
                person: member.person.to_text(),
                role: member.role,
                devices: member.devices.len() as u32,
                friend: circle.friend(&member.person).is_some(),
            })
            .collect())
    }

    pub(super) fn person_with_keys(&self, groups: &Groups, who: PersonId) -> Result<Person, Error> {
        self.person_with_keys_in(&groups.keys, &groups.bundles, &who)
    }

    pub(super) fn person_with_keys_in(
        &self,
        keys: &GroupKeys,
        known: &BTreeMap<EndpointId, Bundle>,
        who: &PersonId,
    ) -> Result<Person, Error> {
        let who = *who;
        let list = if Some(who) == self.node.person() {
            self.node.own_list()
        } else {
            self.node.circle().friend(&who).map(|friend| friend.list.clone())
        };
        let list = list.ok_or_else(|| {
            let name = self.profile_of(&who.to_text()).map(|profile| profile.name).unwrap_or_else(|| "this person".into());
            Error::Refused(format!("{name} is not a friend"))
        })?;
        let me = self.node.id();
        let bundles = list
            .devices()
            .iter()
            .filter_map(|entry| {
                let endpoint = entry.device.endpoint;
                let bundle = if endpoint == me { Some(keys.bundle()) } else { known.get(&endpoint).cloned() };
                bundle.map(|bundle| (endpoint, bundle))
            })
            .collect();
        Ok(Person { list, bundles })
    }

    pub async fn create_group(&self, name: String, members: Vec<String>) -> Result<GroupInfo, Error> {
        let mut groups = self.groups.lock().await;
        let me = self.node.person().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        let mine = self.person_with_keys(&groups, me)?;
        let mut others = Vec::new();
        for who in &members {
            let who = person(who)?;
            if who != me {
                others.push((self.person_with_keys(&groups, who)?, Role::Member));
            }
        }
        let (group, entries) = Group::create(&self.ground.device, &groups.keys, mine, others, &name, crate::now()).map_err(refused)?;
        let info = self.info(&group);
        let to = group.devices();
        let id = group.id();
        groups.groups.insert(id, group);
        self.save_group(&groups, id, true).await?;
        self.save_index(&groups);
        self.open_door(&groups);
        drop(groups);
        self.send_out(Outgoing { to, wires: GroupWire::batches(entries), dial: true });
        Ok(info)
    }

    pub(crate) async fn send_group_payload(&self, id: &str, payload: Payload) -> Result<DataId, Error> {
        let mut sent = None;
        self.act(id, |group, device, keys, _, _| {
            let (data, entries) = group.send(device, keys, &payload, crate::now()).map_err(refused)?;
            sent = Some(data);
            Ok(entries)
        })
        .await?;
        Ok(sent.expect("sent"))
    }

    pub(super) async fn act(
        &self,
        id: &str,
        act: impl FnOnce(&mut Group, &Device, &GroupKeys, &Self, &Groups) -> Result<Vec<Entry>, Error>,
    ) -> Result<Vec<Entry>, Error> {
        let id = group_id(id)?;
        let mut groups = self.groups.lock().await;
        let mut group = groups.groups.remove(&id).ok_or_else(|| Error::Refused("no such group".into()))?;
        let before: BTreeSet<EndpointId> = group.devices().into_iter().collect();
        let acted = act(&mut group, &self.ground.device, &groups.keys, self, &groups);
        let after: BTreeSet<EndpointId> = group.devices().into_iter().collect();
        groups.groups.insert(id, group);
        let entries = acted?;
        self.save_group(&groups, id, true).await?;
        self.open_door(&groups);
        drop(groups);
        self.send_out(Outgoing { to: before.union(&after).copied().collect(), wires: GroupWire::batches(entries.clone()), dial: true });
        let welcomed: Vec<EndpointId> = after.difference(&before).copied().collect();
        if !welcomed.is_empty() {
            let groups = self.groups.lock().await;
            if let Some(group) = groups.groups.get(&id) {
                let history = group.wanted(&Have::new(id));
                self.send_out(Outgoing { to: welcomed, wires: GroupWire::batches(history), dial: true });
            }
        }
        Ok(entries)
    }

    pub async fn add_to_group(&self, id: &str, who: &str, role: Role) -> Result<(), Error> {
        let who = person(who)?;
        self.act(id, |group, device, keys, me, groups| {
            let person = me.person_with_keys(groups, who)?;
            group.add(device, keys, person, role, crate::now()).map_err(refused)
        })
        .await?;
        self.emit(BurrowEvent::GroupChanged { group: id.to_string() });
        Ok(())
    }

    pub async fn remove_from_group(&self, id: &str, who: &str) -> Result<(), Error> {
        let who = person(who)?;
        self.act(id, |group, device, keys, _, _| group.remove(device, keys, who, crate::now()).map_err(refused)).await?;
        self.emit(BurrowEvent::GroupChanged { group: id.to_string() });
        Ok(())
    }

    pub async fn set_group_role(&self, id: &str, who: &str, role: Role) -> Result<(), Error> {
        let who = person(who)?;
        self.act(id, |group, device, keys, _, _| group.set_role(device, keys, who, role, crate::now()).map_err(refused)).await?;
        self.emit(BurrowEvent::GroupChanged { group: id.to_string() });
        Ok(())
    }

    pub async fn leave_group(&self, id: &str) -> Result<(), Error> {
        let me = self.node.person().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        self.act(id, |group, device, keys, _, _| group.remove(device, keys, me, crate::now()).map_err(refused)).await?;
        Ok(())
    }

    pub async fn rename_group(&self, id: &str, name: String) -> Result<(), Error> {
        self.act(id, |group, device, keys, _, _| {
            group.send(device, keys, &Payload::Info { name }, crate::now()).map(|(_, entries)| entries).map_err(refused)
        })
        .await?;
        self.emit(BurrowEvent::GroupChanged { group: id.to_string() });
        Ok(())
    }

    pub async fn send_to_group(
        &self,
        id: &str,
        text: String,
        reply_to: Option<Vec<u8>>,
        attachments: Vec<Attachment>,
    ) -> Result<InboxEntry, Error> {
        if text.len() > crate::MAX_TEXT {
            return Err(Error::Refused("the message is too long".into()));
        }
        let reply = reply_to.as_deref().map(read_data_id).transpose()?;
        let payload = Payload::Message { text: text.clone(), reply_to: reply, attachments: attachments.clone() };
        let mut sent = None;
        self.act(id, |group, device, keys, _, _| {
            let (data, entries) = group.send(device, keys, &payload, crate::now()).map_err(refused)?;
            sent = Some(data);
            Ok(entries)
        })
        .await?;
        let data = sent.expect("sent");
        let mut entry = entry(data_id(data), InboxEntryKind::Group, self.me_text(), true, crate::now(), text);
        entry.reply_to = reply_to;
        entry.attachments = attachments;
        self.keep_own(&conversation(group_id(id)?), entry).await
    }

    pub(crate) async fn share_prekey(&self, friend: PersonId) {
        let Some(list) = self.node.circle().friend(&friend).map(|friend| friend.list.clone()) else { return };
        let bundle = self.groups.lock().await.keys.bundle();
        let to = list.devices().iter().map(|entry| entry.device.endpoint).collect();
        self.send_out(Outgoing { to, wires: vec![GroupWire::Prekey(Box::new(bundle))], dial: true });
    }

    pub(super) fn send_out(&self, outgoing: Outgoing) {
        let me = self.node.id();
        let quiet = self.group_quiet.clone();
        for device in outgoing.to.into_iter().filter(|device| *device != me) {
            let connected = self.node.connected(&device);
            let resting = quiet.lock().expect("quiet").get(&device).is_some_and(|since| since.elapsed() < QUIET);
            let dial = outgoing.dial && !resting;
            if !dial && !connected {
                continue;
            }
            let (node, wires, quiet) = (self.node.clone(), outgoing.wires.clone(), quiet.clone());
            tokio::spawn(async move {
                for wire in wires {
                    if node.send_group(device, &wire, dial).await.is_err() {
                        if dial && !node.connected(&device) {
                            quiet.lock().expect("quiet").insert(device, std::time::Instant::now());
                        }
                        return;
                    }
                }
                quiet.lock().expect("quiet").remove(&device);
            });
        }
    }

    pub(super) async fn save_group(&self, groups: &Groups, id: GroupId, durable: bool) -> Result<(), Error> {
        let Some(group) = groups.groups.get(&id) else { return Ok(()) };
        let bytes = postcard::to_stdvec(group).expect("a group encodes");
        let key = keys::group(&id.to_text());
        if durable {
            self.ground.store.now(&key, bytes, StorageKind::State).await
        } else {
            self.ground.store.later(&key, bytes, StorageKind::State);
            Ok(())
        }
    }

    pub(super) fn save_index(&self, groups: &Groups) {
        let index: Vec<GroupId> = groups.groups.keys().copied().collect();
        self.ground.store.later(keys::GROUP_INDEX, postcard::to_stdvec(&index).expect("encodes"), StorageKind::State);
    }

    pub(super) fn save_bundles(&self, groups: &Groups) {
        let bundles: Vec<(EndpointId, Bundle)> = groups.bundles.iter().map(|(device, bundle)| (*device, bundle.clone())).collect();
        self.ground.store.later(keys::GROUP_BUNDLES, postcard::to_stdvec(&bundles).expect("encodes"), StorageKind::State);
    }

    pub(super) fn open_door(&self, groups: &Groups) {
        self.node.set_group_door(Door::of(groups.groups.values(), self.node.id(), groups.keys.bundle()));
    }
}
