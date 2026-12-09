use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Weak};

use iroh::EndpointId;

use super::App;
use super::events::{BurrowEvent, entry};
use super::groups::*;
use super::inbox::{InboxEntryKind, Incoming};
use super::storage::{StorageKind, keys};
use crate::groups::{Change, Entry, Event, Group, GroupId, GroupWire, Have, MAX_CHAIN, Payload, Person};
use crate::node::GroupIn;
use crate::{DeviceList, Node, PersonId, Rollover};

pub(crate) async fn pump(me: Weak<App>, node: Arc<Node>) {
    while let Some(heard) = node.next_group().await {
        let Some(burrow) = me.upgrade() else { return };
        burrow.handle_group(heard).await;
    }
}

impl App {
    pub(crate) async fn start_groups(&self) {
        let groups = self.groups.lock().await;
        self.open_door(&groups);
        drop(groups);
        self.sync_groups().await;
    }

    pub(crate) async fn sync_groups(&self) {
        self.group_quiet.lock().expect("quiet").clear();
        let groups = self.groups.lock().await;
        let outgoing: Vec<Outgoing> = groups
            .groups
            .values()
            .filter(|group| group.is_member())
            .map(|group| Outgoing { to: group.devices(), wires: vec![GroupWire::Have(group.have())], dial: true })
            .collect();
        drop(groups);
        for out in outgoing {
            self.send_out(out);
        }
    }

    pub(crate) async fn keep_groups(&self) {
        let now = crate::now();
        let mut groups = self.groups.lock().await;
        if groups.keys.refresh(now)
            && let Err(error) = self.ground.store.now(keys::GROUP_KEYS, groups.keys.to_bytes(), StorageKind::Secret).await
        {
            return self.trouble(error);
        }
        let mut outgoing = Vec::new();
        let mut changed = Vec::new();
        let moves = self.moves(&groups);
        let Groups { keys, groups: all, bundles } = &mut *groups;
        for (id, group) in all.iter_mut().filter(|(_, group)| group.is_member()) {
            let before: BTreeSet<EndpointId> = group.devices().into_iter().collect();
            let mut entries = group.refresh_prekey(&self.ground.device, keys, now).unwrap_or_default();
            for member in group.members() {
                if let Ok(person) = self.person_with_keys_in(keys, bundles, &member.person)
                    && self.writes_devices_of(&person.list, &before)
                {
                    entries.extend(group.update_devices(&self.ground.device, keys, person, now).unwrap_or_default());
                }
            }
            for member in group.members() {
                if let Some((chain, person)) = moves.get(&member.person) {
                    entries.extend(group.move_seat(&self.ground.device, keys, chain.clone(), person.clone(), now).unwrap_or_default());
                }
            }
            if entries.is_empty() {
                continue;
            }
            let after: BTreeSet<EndpointId> = group.devices().into_iter().collect();
            outgoing.push(Outgoing { to: before.union(&after).copied().collect(), wires: GroupWire::batches(entries), dial: true });
            let welcomed: Vec<EndpointId> = after.difference(&before).copied().collect();
            if !welcomed.is_empty() {
                outgoing.push(Outgoing { to: welcomed, wires: GroupWire::batches(group.wanted(&Have::new(*id))), dial: true });
            }
            changed.push(*id);
        }
        for id in changed {
            if let Err(error) = self.save_group(&groups, id, true).await {
                self.trouble(error);
            }
        }
        self.open_door(&groups);
        drop(groups);
        for out in outgoing {
            self.send_out(out);
        }
    }

    fn writes_devices_of(&self, list: &DeviceList, ready: &BTreeSet<EndpointId>) -> bool {
        let me = self.node.id();
        let present: Vec<EndpointId> = list.devices().iter().map(|entry| entry.device.endpoint).filter(|d| ready.contains(d)).collect();
        if present.is_empty() {
            return true;
        }
        if list.find(&me).is_none() {
            return false;
        }
        list.keeper().is_none_or(|keeper| keeper == me || !present.contains(&keeper) || !self.node.connected(&keeper))
    }

    fn moves(&self, groups: &Groups) -> BTreeMap<PersonId, (Vec<(Rollover, DeviceList)>, Person)> {
        let circle = self.node.circle();
        let mut moves = BTreeMap::new();
        for member in groups.groups.values().filter(|group| group.is_member()).flat_map(Group::members) {
            let mut chain: Vec<(Rollover, DeviceList)> = Vec::new();
            let mut at = member.person;
            while chain.len() < MAX_CHAIN
                && let Some(link) = circle.rollover_from(&at)
            {
                at = link.0.to();
                chain.push(link);
            }
            if !chain.is_empty()
                && let Ok(person) = self.person_with_keys(groups, at)
            {
                moves.insert(member.person, (chain, person));
            }
        }
        moves
    }

    async fn reach_member(&self, device: EndpointId) {
        self.group_quiet.lock().expect("quiet").remove(&device);
        let groups = self.groups.lock().await;
        let wires: Vec<GroupWire> = groups
            .groups
            .values()
            .filter(|group| group.is_member() && group.devices().contains(&device))
            .map(|group| GroupWire::Have(group.have()))
            .collect();
        drop(groups);
        if !wires.is_empty() {
            self.send_out(Outgoing { to: vec![device], wires, dial: true });
        }
    }

    pub(crate) async fn handle_group(self: &Arc<Self>, heard: GroupIn) {
        let (peer, heard) = match heard {
            GroupIn::Reachable(device) => return self.reach_member(device).await,
            GroupIn::Met(peer) => (peer, None),
            GroupIn::Wire(peer, wire) => (peer, Some(wire)),
        };
        let device = peer.device.endpoint;
        let own = peer.person().is_some() && peer.person() == self.node.person();
        let friend = peer.person().is_some_and(|p| self.node.circle().friend(&p).is_some());
        let mut groups = self.groups.lock().await;
        match heard {
            None => {
                self.group_quiet.lock().expect("quiet").remove(&device);
                let wires: Vec<GroupWire> = groups
                    .groups
                    .values()
                    .filter(|group| group.is_member() && group.devices().contains(&device))
                    .map(|group| GroupWire::Have(group.have()))
                    .collect();
                drop(groups);
                self.send_out(Outgoing { to: vec![device], wires, dial: false });
            }
            Some(GroupWire::Prekey(bundle)) => {
                if (own || friend) && crate::groups::bundle_fits(&bundle, &peer.device) {
                    let fresh = groups.bundles.insert(device, *bundle.clone()).as_ref() != Some(&*bundle);
                    if fresh {
                        self.save_bundles(&groups);
                    }
                    if fresh {
                        drop(groups);
                        self.keep_groups().await;
                    }
                }
            }
            Some(GroupWire::Have(have)) => {
                if !groups.groups.contains_key(&have.group) {
                    drop(groups);
                    if own || friend {
                        self.send_out(Outgoing { to: vec![device], wires: vec![GroupWire::Have(Have::new(have.group))], dial: false });
                    }
                    return;
                }
                let Some(group) = groups.groups.get(&have.group).filter(|g| g.is_member() && g.devices().contains(&device)) else {
                    return;
                };
                let wires = GroupWire::batches(group.wanted(&have));
                drop(groups);
                self.send_out(Outgoing { to: vec![device], wires, dial: false });
                if !own {
                    self.delivered_in_group(&have).await;
                }
            }
            Some(GroupWire::Entries(entries)) => {
                let Some(id) = entries.first().map(Entry::group) else { return };
                let known = groups.groups.contains_key(&id);
                if !known {
                    if !(own || friend) {
                        return;
                    }
                    let Some(first) = entries.iter().find(|entry| entry.op().is_some_and(|op| matches!(op.change, Change::Create { .. })))
                    else {
                        drop(groups);
                        self.send_out(Outgoing { to: vec![device], wires: vec![GroupWire::Have(Have::new(id))], dial: false });
                        return;
                    };
                    let Some(me) = self.node.person() else { return };
                    let Some(group) = Group::join(first, me, self.node.id(), &groups.keys) else { return };
                    groups.groups.insert(id, group);
                } else if !(own || groups.groups[&id].devices().contains(&device)) {
                    return;
                }
                let Groups { keys, groups: all, .. } = &mut *groups;
                let group = all.get_mut(&id).expect("held");
                let received = group.receive(entries, keys, crate::now());
                if !known && !group.is_member() {
                    all.remove(&id);
                    return;
                }
                let member = group.is_member();
                let devices = group.devices();
                let joined = received.events.contains(&Event::Joined);
                let have = group.have();
                if let Err(error) = self.save_group(&groups, id, false).await {
                    self.trouble(error);
                }
                if !known {
                    self.save_index(&groups);
                }
                self.open_door(&groups);
                drop(groups);
                let others: Vec<EndpointId> = devices.iter().copied().filter(|d| *d != device).collect();
                if member && !received.fresh.is_empty() {
                    self.send_out(Outgoing { to: vec![device], wires: vec![GroupWire::Have(have.clone())], dial: false });
                    self.send_out(Outgoing { to: others.clone(), wires: GroupWire::batches(received.fresh), dial: false });
                }
                if joined {
                    self.send_out(Outgoing { to: others, wires: vec![GroupWire::Have(have)], dial: true });
                }
                self.take_group_events(id, received.events).await;
                if joined {
                    self.keep_groups().await;
                }
            }
            Some(GroupWire::Hello { .. }) => {}
        }
    }

    async fn take_group_events(self: &Arc<Self>, id: GroupId, events: Vec<Event>) {
        let me = self.node.person();
        let name = id.to_text();
        let mut incoming = Vec::new();
        let mut changed = false;
        for event in events {
            match event {
                Event::Joined => self.emit(BurrowEvent::GroupJoined { group: name.clone() }),
                Event::Left => self.emit(BurrowEvent::GroupLeft { group: name.clone() }),
                Event::Member { .. } | Event::Devices { .. } => changed = true,
                Event::Emptied { person } => {
                    changed = true;
                    self.emit(BurrowEvent::GroupSeatEmptied { group: name.clone(), person: person.to_text() });
                }
                Event::Data { author, .. } if self.node.circle().blocked(&author) => {}
                Event::Data { id: data, author, sent, payload } => match payload {
                    Payload::Info { .. } => changed = true,
                    Payload::Message { text, reply_to, attachments } => {
                        let mut entry = entry(data_id(data), InboxEntryKind::Group, author.to_text(), Some(author) == me, sent, text);
                        entry.reply_to = reply_to.map(data_id);
                        entry.attachments = attachments;
                        incoming.push(Incoming { person: conversation(id), entry });
                    }
                    Payload::Read { up_to } => self.take_group_read(id, author.to_text(), up_to).await,
                    Payload::Retract { on } => {
                        let change = super::inbox::Change { on: data_id(on), author: author.to_text(), text: None, at: sent };
                        self.take_change(&conversation(id), change).await;
                    }
                    Payload::Edit { on, text } => {
                        let change = super::inbox::Change { on: data_id(on), author: author.to_text(), text: Some(text), at: sent };
                        self.take_change(&conversation(id), change).await;
                    }
                    payload => self.take_group_moment(id, data, author, sent, payload).await,
                },
            }
        }
        if changed {
            self.emit(BurrowEvent::GroupChanged { group: name });
        }
        if incoming.is_empty() {
            return;
        }
        match self.inbox.add(incoming, crate::now()).await {
            Ok((stored, dropped)) => {
                if let Err(error) = self.ground.store.flush().await {
                    self.trouble(error);
                }
                self.forget_attachments(dropped).await;
                for Incoming { person, entry } in stored {
                    self.prefetch(&person, &entry);
                    let muted = self.is_muted(&entry.author);
                    self.emit(BurrowEvent::Message { person, entry, muted });
                }
            }
            Err(error) => self.trouble(error),
        }
    }
}

impl App {
    async fn delivered_in_group(&self, have: &Have) {
        let mine = crate::groups::DeviceId::from(self.node.id());
        let ids: Vec<Vec<u8>> = have
            .held_data(&mine, DELIVERY_WINDOW)
            .into_iter()
            .map(|number| data_id(crate::groups::DataId { device: mine, number }))
            .collect();
        if ids.is_empty() {
            return;
        }
        let person = conversation(have.group);
        match self.inbox.delivered(&person, &ids).await {
            Ok(marked) if !marked.is_empty() => self.emit(BurrowEvent::Delivered { person, ids: marked }),
            Ok(_) => {}
            Err(error) => self.trouble(error),
        }
    }
}

const DELIVERY_WINDOW: u64 = 256;
