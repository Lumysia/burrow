use std::sync::Arc;

use super::{
    App, Profile,
    events::own_entry,
    inbox::{Conversation, InboxEntry, InboxEntryKind, letter_id},
};
use crate::{Attachment, Error, Invite, PersonId};

#[derive(Clone, Debug, uniffi::Record)]
pub struct Me {
    pub person: String,
    pub device: String,
    pub friend_code: String,
    pub keeper: bool,
    pub holds_root: bool,
    pub removed: bool,
    pub recovering: bool,
    pub profile: Option<Profile>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FriendInfo {
    pub person: String,
    pub name: String,
    pub profile: Option<Profile>,
    pub devices: Vec<String>,
    pub keys_ready: bool,
    pub muted: bool,
    pub notes: std::collections::HashMap<String, String>,
    pub presence: crate::Presence,
    pub last_seen: u64,
    pub compat: Option<crate::session::Compat>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct SentRequest {
    pub person: String,
    pub sent: u64,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct RequestInfo {
    pub person: String,
    pub name: String,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct DeviceInfo {
    pub device: String,
    pub label: String,
    pub added: u64,
    pub this: bool,
    pub keeper: bool,
    pub presence: crate::Presence,
    pub last_seen: u64,
    pub color: Option<String>,
    pub compat: Option<crate::session::Compat>,
}

pub(crate) fn person(text: &str) -> Result<PersonId, Error> {
    PersonId::from_text(text.trim()).ok_or_else(|| Error::Refused(format!("not a person id: {text}")))
}

impl App {
    pub fn me(&self) -> Result<Me, Error> {
        let list = self.node.own_list().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        Ok(Me {
            person: list.person().to_text(),
            device: self.node.id().to_z32(),
            friend_code: list.person().friend_code(),
            keeper: self.node.is_keeper(),
            holds_root: self.holds_root(),
            removed: self.node.removed(),
            recovering: self.node.recovering(),
            profile: self.own_profile(),
        })
    }

    pub fn devices(&self) -> Vec<DeviceInfo> {
        let Some(list) = self.node.own_list() else { return Vec::new() };
        let seen = self.refresh_seen();
        list.devices()
            .iter()
            .map(|e| DeviceInfo {
                last_seen: if e.device.endpoint == self.node.id() {
                    crate::now()
                } else {
                    seen.get(&e.device.endpoint.to_z32()).copied().unwrap_or(0)
                },
                device: e.device.endpoint.to_z32(),
                label: self.node.device_name(&e.device.endpoint).unwrap_or_else(|| e.label.clone()),
                color: self.node.device_color(&e.device.endpoint),
                added: e.added,
                this: e.device.endpoint == self.node.id(),
                keeper: list.keeper() == Some(e.device.endpoint),
                presence: self.device_presence(&e.device.endpoint),
                compat: (e.device.endpoint != self.node.id()).then(|| self.node.compat([e.device.endpoint])).flatten(),
            })
            .collect()
    }

    pub fn friends(&self) -> Vec<FriendInfo> {
        let seen = self.refresh_seen();
        self.node
            .circle()
            .friends()
            .map(|(p, f)| FriendInfo {
                last_seen: f.list.devices().iter().filter_map(|e| seen.get(&e.device.endpoint.to_z32())).copied().max().unwrap_or(0),
                person: p.to_text(),
                name: f.name.clone(),
                profile: self.profile_of(&p.to_text()),
                devices: f.list.devices().iter().map(|e| e.device.endpoint.to_z32()).collect(),
                keys_ready: self.node.pair_with(p).is_some(),
                muted: self.node.circle().muted(p),
                notes: self.node.friend_notes(p),
                presence: self.presence_of(&p.to_text(), &f.list),
                compat: self.node.compat(f.list.devices().iter().map(|e| e.device.endpoint)),
            })
            .collect()
    }

    pub fn requests(&self) -> Vec<RequestInfo> {
        self.node.circle().requests().into_iter().map(|(person, name)| RequestInfo { person: person.to_text(), name }).collect()
    }

    pub fn sent_requests(&self) -> Vec<SentRequest> {
        self.node.circle().sent_requests().into_iter().map(|(person, sent)| SentRequest { person: person.to_text(), sent }).collect()
    }

    pub fn set_presence(&self, presence: crate::Presence, friends: Option<crate::Presence>) -> Result<(), Error> {
        let friends = friends.unwrap_or_else(|| presence.clone());
        presence.check()?;
        friends.check()?;
        self.node.set_presence(presence, friends);
        Ok(())
    }

    pub(crate) fn heard_presence(&self, person: &str, device: &str, presence: &crate::Presence) {
        self.presences.lock().expect("presences").entry(person.to_string()).or_default().insert(device.to_string(), presence.clone());
    }

    fn refresh_seen(&self) -> std::collections::BTreeMap<String, u64> {
        let mut devices: Vec<iroh::EndpointId> =
            self.node.own_list().map(|l| l.devices().iter().map(|e| e.device.endpoint).collect()).unwrap_or_default();
        devices
            .extend(self.node.circle().friends().flat_map(|(_, f)| f.list.devices().iter().map(|e| e.device.endpoint).collect::<Vec<_>>()));
        devices.retain(|d| *d != self.node.id());
        let mut seen = self.seen.lock().expect("seen");
        let before = seen.clone();
        seen.retain(|device, _| devices.iter().any(|d| d.to_z32() == *device));
        for device in &devices {
            if let Some(at) = self.node.last_seen(device) {
                let kept = seen.entry(device.to_z32()).or_default();
                *kept = (*kept).max(at);
            }
        }
        if *seen != before {
            self.ground.store.later(
                super::storage::keys::SEEN,
                postcard::to_stdvec(&*seen).expect("encodes"),
                super::storage::StorageKind::State,
            );
        }
        seen.clone()
    }

    fn device_presence(&self, device: &iroh::EndpointId) -> crate::Presence {
        if *device == self.node.id() {
            return self.node.presence().unwrap_or(crate::Presence::Online);
        }
        let me = self.node.person().map(|p| p.to_text()).unwrap_or_default();
        if !self.node.connected(device) {
            return crate::Presence::Offline;
        }
        let heard = self.presences.lock().expect("presences").get(&me).and_then(|d| d.get(&device.to_z32()).cloned());
        heard.unwrap_or(crate::Presence::Online)
    }

    fn presence_of(&self, person: &str, list: &crate::DeviceList) -> crate::Presence {
        let presences = self.presences.lock().expect("presences");
        let heard = presences.get(person);
        let rank = |p: &crate::Presence| match p {
            crate::Presence::Offline => 0,
            crate::Presence::Online => 1,
            crate::Presence::Active { .. } => 2,
        };
        list.devices()
            .iter()
            .filter(|e| self.node.connected(&e.device.endpoint))
            .map(|e| heard.and_then(|h| h.get(&e.device.endpoint.to_z32())).cloned().unwrap_or(crate::Presence::Online))
            .max_by_key(rank)
            .unwrap_or(crate::Presence::Offline)
    }

    pub fn invite(&self) -> Result<String, Error> {
        Ok(self.node.invite().ok_or_else(|| Error::Refused("this device has no person yet".into()))?.link(self.scheme()))
    }

    fn presented_name(&self) -> Result<String, Error> {
        self.node
            .own_profile()
            .map(|p| p.name)
            .filter(|name| !name.is_empty())
            .ok_or_else(|| Error::Refused("set this person's name first (setProfile); friends see it".into()))
    }

    pub async fn request(&self, invite: &str) -> Result<String, Error> {
        let invite = Invite::read(invite).ok_or_else(|| Error::Refused("not an invite link".into()))?;
        self.node.request(&invite, self.presented_name()?).await?;
        Ok(invite.person.to_text())
    }

    pub async fn accept(self: &Arc<Self>, who: &str) -> Result<(), Error> {
        self.node.accept(person(who)?, self.presented_name()?).await?;
        self.tell_profile_if_due(who);
        self.share_prekey(person(who)?).await;
        Ok(())
    }

    pub fn rename_friend(&self, who: &str, name: String) -> Result<(), Error> {
        self.node.rename_friend(person(who)?, name)
    }

    pub async fn decline(&self, who: &str) -> Result<(), Error> {
        self.node.decline(person(who)?).await
    }

    pub async fn remove(&self, who: &str) -> Result<(), Error> {
        self.node.remove(person(who)?).await?;
        self.forget_profile(who);
        Ok(())
    }

    pub async fn send(
        &self,
        who: &str,
        text: String,
        reply_to: Option<Vec<u8>>,
        attachments: Vec<Attachment>,
    ) -> Result<InboxEntry, Error> {
        let reply = match &reply_to {
            Some(id) => Some(<[u8; 16]>::try_from(id.as_slice()).map_err(|_| Error::Refused("not a message id".into()))?),
            None => None,
        };
        let to = person(who)?;
        let id = self.node.send_direct(to, &text, reply, attachments.clone()).await?;
        let me = self.node.person().map(|p| p.to_text()).unwrap_or_default();
        let mut entry = own_entry(id.to_vec(), InboxEntryKind::Direct, me, crate::now(), text);
        entry.reply_to = reply_to;
        entry.attachments = attachments;
        let mut kept = self.keep_own(who, entry).await?;
        if self.node.taken_by(&to, &id) && !self.inbox.delivered(who, &[id.to_vec()]).await?.is_empty() {
            kept.delivered = true;
        }
        Ok(kept)
    }

    pub async fn post(&self, who: &str, text: String) -> Result<InboxEntry, Error> {
        self.node.post(person(who)?, text.as_bytes()).await?;
        let sent = crate::now();
        let me = self.node.person().map(|p| p.to_text()).unwrap_or_default();
        let id = letter_id(&me, sent, text.as_bytes());
        self.keep_own(who, own_entry(id, InboxEntryKind::Letter, me, sent, text)).await
    }

    pub async fn conversations(&self) -> Result<Vec<Conversation>, Error> {
        let mut conversations = self.inbox.conversations().await?;
        for conversation in &mut conversations {
            conversation.muted = self.is_muted(&conversation.person);
            conversation.read_by = self.inbox.read_marks(&conversation.person).await?;
        }
        Ok(conversations)
    }

    pub async fn messages(&self, who: &str, before: Option<u64>, limit: u32) -> Result<Vec<InboxEntry>, Error> {
        self.inbox.messages(who, before, limit).await
    }

    pub async fn forget_conversation(&self, who: &str) -> Result<(), Error> {
        let dropped = self.inbox.forget(who).await?;
        self.forget_attachments(dropped).await;
        Ok(())
    }
}
