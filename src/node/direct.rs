use serde::{Deserialize, Serialize};

use super::*;
use crate::{DevicePublic, Draft, Item};

pub const MAX_TEXT: usize = 16 * 1024;
const DIRECT: u16 = 1;
const CHANGE: u16 = 3;
const READ: u16 = 4;
const PROFILE: u16 = 6;

#[derive(Serialize, Deserialize)]
struct Direct {
    text: String,
    reply_to: Option<[u8; 16]>,
    attachments: Vec<crate::Attachment>,
}

#[derive(Serialize, Deserialize)]
struct Change {
    on: [u8; 16],
    text: Option<String>,
}

enum Surfaced {
    Direct(Direct),
    Change(Change),
    Read([u8; 16]),
    Moment(Vec<super::moments::MomentNote>),
}

impl Node {
    pub async fn send_direct(
        self: &Arc<Self>,
        person: PersonId,
        text: &str,
        reply_to: Option<[u8; 16]>,
        attachments: Vec<crate::Attachment>,
    ) -> Result<[u8; 16], Error> {
        self.usable()?;
        if text.len() > MAX_TEXT {
            return Err(Error::Refused(format!("a text over {} KiB goes as an attachment", MAX_TEXT / 1024)));
        }
        if attachments.len() > crate::MAX_ATTACHMENTS {
            return Err(Error::Refused(format!("too many attachments: at most {}", crate::MAX_ATTACHMENTS)));
        }
        let attachments_empty = attachments.is_empty();
        let content = postcard::to_stdvec(&Direct { text: text.to_owned(), reply_to, attachments }).expect("a message encodes");
        let id = self.send_item(person, DIRECT, content, true).await?;
        if attachments_empty {
            self.fall_back_to_letter(person, id, text);
        }
        Ok(id)
    }

    pub(crate) async fn post_profile(self: &Arc<Self>, person: PersonId, name: &str, picture: Option<Vec<u8>>, fields: crate::Fields) {
        let content = postcard::to_stdvec(&(name, picture, fields)).expect("a profile encodes");
        let _ = self.send_item(person, PROFILE, content, false).await;
    }

    pub async fn send_change(self: &Arc<Self>, person: PersonId, on: [u8; 16], text: Option<String>) -> Result<[u8; 16], Error> {
        if text.as_ref().is_some_and(|t| t.len() > MAX_TEXT) {
            return Err(Error::Refused(format!("a text over {} KiB goes as an attachment", MAX_TEXT / 1024)));
        }
        let content = postcard::to_stdvec(&Change { on, text }).expect("a change encodes");
        self.send_item(person, CHANGE, content, true).await
    }

    pub async fn send_read(self: &Arc<Self>, person: PersonId, up_to: [u8; 16]) -> Result<[u8; 16], Error> {
        self.send_item(person, READ, postcard::to_stdvec(&up_to).expect("an id encodes"), false).await
    }

    pub(super) async fn send_item(self: &Arc<Self>, person: PersonId, kind: u16, content: Vec<u8>, own: bool) -> Result<[u8; 16], Error> {
        self.usable()?;
        let me = self.person().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        let copies = own;
        let own = self.own_list().ok_or_else(|| Error::Refused("this device has no list".into()))?;
        let theirs: Vec<DevicePublic> = if person == me {
            Vec::new()
        } else {
            let friend = self.circle().friend(&person).cloned().ok_or_else(|| Error::Refused("not a friend".into()))?;
            friend.list.devices().iter().map(|e| e.device.clone()).collect()
        };
        let mine = self.id();
        let copies = copies || person == me;
        let recipients: Vec<(PersonId, DevicePublic)> = theirs
            .into_iter()
            .map(|d| (person, d))
            .chain(own.devices().iter().filter(|e| copies && e.device.endpoint != mine).map(|e| (me, e.device.clone())))
            .collect();
        if recipients.is_empty() {
            return Ok(crate::suite::random::<16>());
        }
        let draft = Draft { from: me, to: person, sent: now(), kind, content: &content };
        let devices: Vec<DevicePublic> = {
            let circle = self.shared.circle.read().expect("circle");
            recipients.iter().map(|(_, d)| circle.receive.sealing_to(d, now())).collect()
        };
        let item =
            Item::seal(&self.shared.local().device, draft, &devices).map_err(|_| Error::Stream("too many devices or too long".into()))?;
        let id = item.id;
        self.shared.change(|circle| {
            circle.items.kept(id, now(), now());
            for (_, device) in &recipients {
                circle.items.put(device.endpoint, item.clone(), now());
            }
        });
        let blobs: Vec<crate::seeds::BlobRef> = attachments_of(kind, &content);
        self.shared.change(|circle| {
            for (blob, _) in &blobs {
                circle.access.allow(*blob, person);
            }
        });
        let node = self.clone();
        tokio::spawn(async move {
            let mut theirs = Vec::new();
            for (owner, device) in recipients {
                let flushing = node.clone();
                let handle = tokio::spawn(async move { flushing.flush(device.endpoint, owner, false).await });
                if owner == person {
                    theirs.push(handle);
                }
            }
            let reached = async {
                for handle in theirs {
                    let _ = handle.await;
                }
            };
            let pending = tokio::time::timeout(HOLD_AFTER, reached).await.is_err();
            node.seed_out(person, item, blobs, pending).await;
        });
        Ok(id)
    }

    pub(super) async fn flush(&self, endpoint: EndpointId, owner: PersonId, again: bool) {
        let waiting = {
            let mut circle = self.shared.circle.write().expect("circle");
            if again { circle.items.waiting_for(&endpoint, now()) } else { circle.items.claim_unreached(&endpoint, now()) }
        };
        if waiting.is_empty() {
            return;
        }
        let Ok(session) = self.link(endpoint.into(), Some(owner)).await else {
            let ids: Vec<[u8; 16]> = waiting.iter().map(|item| item.id).collect();
            self.shared.circle.write().expect("circle").items.unreach(&endpoint, &ids);
            if self.circle().mailboxes.offered.contains_key(&owner)
                && let Some(node) = self.shared.node.get().and_then(std::sync::Weak::upgrade)
            {
                let items = waiting.clone();
                tokio::spawn(async move { node.deposit_for(owner, &items).await });
            }
            if let Some(node) = self.shared.node.get().and_then(std::sync::Weak::upgrade) {
                node.mail_soon(endpoint);
            }
            if self.circle().friend(&owner).is_some()
                && let Some(node) = self.shared.node.get().and_then(std::sync::Weak::upgrade)
            {
                let items = waiting.clone();
                tokio::spawn(async move {
                    for item in items {
                        node.seed_out(owner, item, Vec::new(), false).await;
                    }
                    node.find_recovered(owner).await;
                });
            }
            let targets = if self.shared.local().list.is_some_and(|l| l.person() == owner) {
                self.circle().own_push.get(&endpoint).cloned().unwrap_or_default()
            } else {
                self.circle().friend(&owner).and_then(|f| f.push.get(&endpoint).cloned()).unwrap_or_default()
            };
            if !targets.is_empty() {
                self.shared.pusher.wake(endpoint, &targets, now()).await;
            }
            return;
        };
        hand_over(&session, &self.shared, waiting).await;
    }

    pub async fn set_push(self: &Arc<Self>, targets: Vec<crate::PushTarget>) -> Result<(), Error> {
        if targets.len() > crate::MAX_TARGETS || !targets.iter().all(crate::PushTarget::valid) {
            return Err(Error::Stream("push targets must be public https addresses, at most four".into()));
        }
        self.shared.change(|circle| circle.push = targets.clone());
        for session in self.shared.open_sessions().into_iter().filter(|s| self.shared.member(s.peer())) {
            let _ = write(&session, &Wire::Push(targets.clone())).await;
        }
        Ok(())
    }

    pub fn taken_by(&self, person: &PersonId, id: &[u8; 16]) -> bool {
        let circle = self.shared.circle.read().expect("circle");
        circle.friend(person).is_some_and(|f| f.list.devices().iter().any(|e| !circle.items.holds(&e.device.endpoint, id)))
    }

    pub async fn confirm(&self, ids: &[Vec<u8>]) {
        let ids: Vec<[u8; 16]> = ids.iter().filter_map(|id| id.as_slice().try_into().ok()).collect();
        let letters: Vec<(PersonId, EndpointId, u64)> = {
            let mut surfaced = self.shared.letters.lock().expect("letters");
            ids.iter().filter_map(|id| surfaced.remove(id)).collect()
        };
        for (person, device, number) in letters {
            if self.shared.change_if(|circle| circle.keep_letter(&person, device, number))
                && let Some(session) = self.shared.sessions.lock().expect("sessions").get(&device).and_then(|live| live.session.upgrade())
            {
                tokio::spawn({
                    let shared = self.shared.clone();
                    async move { super::serve::acknowledge(&session, &shared, &person).await }
                });
            }
        }
        let pending = ids.iter().any(|id| self.shared.circle.read().expect("circle").items.pending(id));
        if !pending {
            return;
        }
        let senders = self.shared.change(|circle| circle.items.confirm(&ids));
        for endpoint in senders {
            let live = self.shared.sessions.lock().expect("sessions").get(&endpoint).and_then(|live| live.session.upgrade());
            if let Some(session) = live {
                send_receipts(&session, &self.shared).await;
            }
        }
    }

    pub async fn catch_up(self: &Arc<Self>) {
        self.follow_proxy_now().await;
        self.reconnect();
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        let mut reaching = tokio::task::JoinSet::new();
        for person in friends {
            let node = self.clone();
            reaching.spawn(async move {
                if node.reach(&person).await.is_err() {
                    node.find_recovered(person).await;
                }
            });
        }
        while reaching.join_next().await.is_some() {}
        self.reach_own();
        self.flush_all().await;
        self.say_owed().await;
        self.tend_mailboxes().await;
        self.wake_mail();
    }

    pub(super) async fn flush_all(&self) {
        let endpoints = self.shared.circle.read().expect("circle").items.endpoints();
        for endpoint in endpoints {
            if let Some(owner) = self.shared.owner(&endpoint) {
                self.flush(endpoint, owner, true).await;
            }
        }
    }
}

pub(super) async fn hand_over(session: &Session, shared: &Shared, waiting: Vec<Item>) {
    let ids: Vec<[u8; 16]> = waiting.iter().map(|item| item.id).collect();
    for (sent, item) in waiting.into_iter().enumerate() {
        let id = item.id;
        if write(session, &Wire::Item(Box::new(item))).await.is_err() {
            shared.circle.write().expect("circle").items.unreach(&session.remote(), &ids[sent..]);
            return;
        }
        shared.circle.write().expect("circle").items.reached(session.remote(), id);
    }
}

fn attachments_of(kind: u16, content: &[u8]) -> Vec<crate::seeds::BlobRef> {
    if kind == super::moments::MOMENTS {
        return super::moments::attachments(content);
    }
    let Some(direct) = crate::strict::<Direct>(content) else { return Vec::new() };
    direct
        .attachments
        .iter()
        .filter_map(|a| Some((<[u8; 32]>::try_from(a.hash.as_slice()).ok()?, crate::attachments::sealed_size(a.size)?)))
        .collect()
}

impl Shared {
    pub(super) fn owner(&self, endpoint: &EndpointId) -> Option<PersonId> {
        if let Some(list) = &self.local.read().expect("local").list
            && list.find(endpoint).is_some()
        {
            return Some(list.person());
        }
        let circle = self.circle.read().expect("circle");
        circle.friends().find(|(_, f)| f.list.find(endpoint).is_some()).map(|(p, _)| *p)
    }

    fn sender_device(&self, own: &DeviceList, person: &PersonId, endpoint: &EndpointId) -> Option<DevicePublic> {
        if own.person() == *person {
            return own.find(endpoint).map(|e| e.device.clone());
        }
        self.circle.read().expect("circle").friend(person)?.list.find(endpoint).map(|e| e.device.clone())
    }

    pub(super) fn receive_item(&self, item: &Item, from: Option<EndpointId>) -> Option<Message> {
        if self.circle.read().expect("circle").items.confirmed(&item.id) {
            return None;
        }
        let local = self.local();
        let own = local.list.as_ref()?;
        let me = own.person();
        let received = self.circle.read().expect("circle").receive.secrets(&local.device.endpoint());
        let opened = item.open(&local.device, &received, |p, e| self.sender_device(own, p, e)).ok()?;
        let mine = opened.from == me;
        if opened.kind == super::carry::OWN {
            return (mine && opened.to == me && self.take_own(&opened.content)).then_some(Message::Synced);
        }
        if !mine && opened.to != me {
            return None;
        }
        let with = if mine { opened.to } else { opened.from };
        let to_myself = mine && with == me;
        if !to_myself {
            self.circle.read().expect("circle").friend(&with)?;
        }
        if opened.kind == PROFILE {
            let newer = self.circle.read().expect("circle").notes().profiles.get(&with).is_none_or(|known| opened.sent >= known.at());
            let (name, picture, fields): (String, Option<Vec<u8>>, crate::Fields) = crate::strict(&opened.content)?;
            let fits = !mine && newer && name.len() <= crate::circle::MAX_NAME && crate::check_fields(&fields).is_ok();
            return fits.then(|| Message::ProfileOf { person: with.to_text(), name, picture, fields: fields.into_iter().collect() });
        }
        let surfaced = match opened.kind {
            DIRECT => Surfaced::Direct(crate::strict(&opened.content)?),
            READ if !mine => Surfaced::Read(crate::strict(&opened.content)?),
            CHANGE => {
                Surfaced::Change(crate::strict::<Change>(&opened.content).filter(|c| c.text.as_ref().is_none_or(|t| t.len() <= MAX_TEXT))?)
            }
            super::moments::MOMENTS => Surfaced::Moment(self.moment_notes(&opened)?),
            _ => return None,
        };
        if !crate::items::in_window(opened.sent, now()) {
            return None;
        }
        let mut taken = crate::items::Taken::Full;
        self.change_if(|circle| {
            let heard = circle.items.heard_from(&opened.id, from);
            taken = circle.items.take(opened.id, opened.sent, from, now());
            !heard && taken != crate::items::Taken::Full
        });
        if matches!(taken, crate::items::Taken::Kept | crate::items::Taken::Full) {
            return None;
        }
        if !self.surfaced.lock().expect("surfaced").insert(opened.id) {
            return None;
        }
        if mine {
            let blobs = attachments_of(opened.kind, &opened.content);
            self.change(|circle| {
                for (blob, _) in &blobs {
                    circle.access.allow(*blob, with);
                }
            });
            if !to_myself {
                self.cover(with, item, blobs);
            }
            if let Surfaced::Direct(direct) = &surfaced
                && !to_myself
                && direct.attachments.is_empty()
                && let Some(node) = self.node.get().and_then(std::sync::Weak::upgrade)
            {
                node.fall_back_to_letter(with, opened.id, &direct.text);
            }
        } else if item.recipients() > own.devices().len() {
            self.pass_on(with, item, [Some(opened.device), from]);
        }
        Some(match surfaced {
            Surfaced::Direct(direct) => Message::Direct {
                id: opened.id.to_vec(),
                with: with.to_text(),
                mine,
                sent: opened.sent,
                text: direct.text,
                reply_to: direct.reply_to.map(|r| r.to_vec()),
                attachments: direct.attachments,
            },
            Surfaced::Moment(notes) => Message::Moment { id: opened.id.to_vec(), with: with.to_text(), mine, notes },
            Surfaced::Read(up_to) => Message::Read { id: opened.id.to_vec(), with: with.to_text(), up_to: up_to.to_vec() },
            Surfaced::Change(change) => Message::Changed {
                id: opened.id.to_vec(),
                with: with.to_text(),
                mine,
                sent: opened.sent,
                on: change.on.to_vec(),
                text: change.text,
            },
        })
    }
}

impl Shared {
    fn cover(&self, friend: PersonId, item: &Item, blobs: Vec<crate::seeds::BlobRef>) {
        let endpoints = self.queue_for(friend, item, [None, None]);
        if let Some(node) = self.node.get().and_then(std::sync::Weak::upgrade) {
            let item = item.clone();
            tokio::spawn(async move {
                for endpoint in endpoints {
                    node.flush(endpoint, friend, false).await;
                }
                node.seed_out(friend, item, blobs, false).await;
            });
        }
    }

    fn pass_on(&self, friend: PersonId, item: &Item, skip: [Option<EndpointId>; 2]) {
        let endpoints = self.queue_for(friend, item, skip);
        if let Some(node) = self.node.get().and_then(std::sync::Weak::upgrade) {
            tokio::spawn(async move {
                for endpoint in endpoints {
                    node.flush(endpoint, friend, false).await;
                }
            });
        }
    }

    fn queue_for(&self, friend: PersonId, item: &Item, skip: [Option<EndpointId>; 2]) -> Vec<EndpointId> {
        let endpoints: Vec<EndpointId> = {
            let circle = self.circle.read().expect("circle");
            let Some(found) = circle.friend(&friend) else { return Vec::new() };
            found.list.devices().iter().map(|e| e.device.endpoint).filter(|e| !skip.contains(&Some(*e))).collect()
        };
        self.change(|circle| {
            for endpoint in &endpoints {
                circle.items.put(*endpoint, item.clone(), now());
            }
        });
        endpoints
    }
}

const HOLD_AFTER: std::time::Duration = std::time::Duration::from_secs(3);

pub(super) async fn send_receipts(session: &Session, shared: &Shared) {
    let endpoint = session.remote();
    let ids = shared.circle.read().expect("circle").items.receipts_for(&endpoint);
    if !ids.is_empty() && write(session, &Wire::Took(ids.clone())).await.is_ok() {
        shared.change(|circle| circle.items.receipts_sent(&endpoint, &ids));
    }
}
