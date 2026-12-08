use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};

use serde::{Deserialize, Serialize};

use super::{
    App, BurrowEvent,
    storage::{StorageKind, Store, keys},
};
use crate::{Avatar, Error, MAX_PICTURE, Message, PersonId, picture_hash};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct Profile {
    pub name: String,
    pub avatar: Avatar,
}

pub const ANIMALS: [&str; 13] =
    ["otter", "panda", "fox", "koala", "penguin", "owl", "rabbit", "turtle", "squid", "hedgehog", "dolphin", "lynx", "cat"];

pub fn animal(name: &str) -> Option<&'static str> {
    let name = name.trim().to_lowercase();
    ANIMALS.into_iter().find(|a| *a == name)
}

#[derive(Clone, Debug, uniffi::Enum)]
pub enum NewAvatar {
    Animal { name: String },
    Picture { bytes: Vec<u8> },
}

#[derive(Default, Serialize, Deserialize)]
pub(crate) struct Profiles {
    friends: BTreeMap<String, Profile>,
    told: BTreeMap<String, [u8; 32]>,
    #[serde(skip)]
    telling: BTreeSet<String>,
}

fn hash_of(profile: &Profile) -> Option<&[u8]> {
    match &profile.avatar {
        Avatar::Picture { hash } => Some(hash),
        Avatar::Animal { .. } => None,
    }
}

fn digest(profile: &Profile) -> [u8; 32] {
    *blake3::hash(&postcard::to_stdvec(profile).expect("a profile encodes")).as_bytes()
}

impl Profiles {
    pub async fn load(store: &Store) -> Result<Self, Error> {
        match store.get(keys::PROFILES).await? {
            None => Ok(Self::default()),
            Some(bytes) => crate::strict(&bytes).ok_or_else(|| Error::Storage("the profiles do not read".into())),
        }
    }

    fn bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(self).expect("profiles encode")
    }

    fn uses(&self, own: Option<&Profile>, hash: &[u8]) -> bool {
        own.into_iter().chain(self.friends.values()).any(|p| hash_of(p) == Some(hash))
    }

    fn due(&self, own: &Profile, device: &str) -> bool {
        self.told.get(device) != Some(&digest(own)) && !self.telling.contains(device)
    }
}

impl App {
    fn save_profiles(&self) {
        let bytes = self.profiles.lock().expect("profiles").bytes();
        self.ground.store.later(keys::PROFILES, bytes, StorageKind::State);
    }

    fn drop_picture_unless_used(&self, hash: Option<Vec<u8>>) {
        let Some(hash) = hash else { return };
        let own = self.own_profile();
        if !self.profiles.lock().expect("profiles").uses(own.as_ref(), &hash) {
            self.ground.store.later_delete(&keys::picture(&hash));
        }
    }

    pub async fn set_profile(self: &Arc<Self>, name: String, avatar: NewAvatar) -> Result<Profile, Error> {
        let old = self.node.own_profile();
        let (avatar, picture) = match avatar {
            NewAvatar::Animal { name } => {
                let known =
                    animal(&name).ok_or_else(|| Error::Refused(format!("{name} is not one of the animals: {}", ANIMALS.join(", "))))?;
                (Avatar::Animal { name: known.into() }, None)
            }
            NewAvatar::Picture { bytes } => {
                if bytes.len() > MAX_PICTURE {
                    return Err(Error::Refused(format!("a picture is at most {MAX_PICTURE} bytes")));
                }
                let hash = picture_hash(&bytes);
                self.ground.store.now(&keys::picture(&hash), bytes.clone(), StorageKind::State).await?;
                let attachment = self.node.attach(bytes, "picture".into(), "image".into()).await?;
                (Avatar::Picture { hash }, Some(attachment))
            }
        };
        self.node.set_own_profile(name.clone(), avatar.clone(), picture.clone())?;
        self.save_now().await?;
        if let Some(old) = old {
            self.let_go_of_own(&old, picture.as_ref()).await;
        }
        let me = self.clone();
        tokio::spawn(async move { me.tell_profiles().await });
        Ok(Profile { name, avatar })
    }

    async fn let_go_of_own(&self, old: &crate::OwnProfile, kept: Option<&crate::Attachment>) {
        if let Some(picture) = &old.picture
            && kept.is_none_or(|k| k.hash != picture.hash)
        {
            let _ = self.node.forget_attachment(picture).await;
        }
        if let Avatar::Picture { hash } = &old.avatar {
            self.drop_picture_unless_used(Some(hash.clone()));
        }
    }

    pub fn own_profile(&self) -> Option<Profile> {
        self.node.own_profile().map(|p| Profile { name: p.name, avatar: p.avatar })
    }

    pub(crate) async fn own_profile_changed(self: &Arc<Self>, before: Option<crate::OwnProfile>) {
        let Some(now) = self.node.own_profile() else { return };
        if let Some(before) = &before {
            self.let_go_of_own(before, now.picture.as_ref()).await;
        }
        if let (Some(picture), Avatar::Picture { hash }) = (&now.picture, &now.avatar)
            && matches!(self.picture(hash).await, Ok(None))
            && let Some(me) = self.node.person()
        {
            match self.node.fetch_attachment(me, picture).await {
                Ok(bytes) if &picture_hash(&bytes) == hash => {
                    if let Err(error) = self.ground.store.now(&keys::picture(hash), bytes, StorageKind::State).await {
                        return self.trouble(error);
                    }
                }
                Ok(_) => return,
                Err(error) => return self.trouble(error),
            }
        }
        if let Some(person) = self.node.person() {
            self.emit(BurrowEvent::Profile { person: person.to_text(), profile: Profile { name: now.name, avatar: now.avatar } });
        }
        self.tell_profiles().await;
    }

    pub fn profile_of(&self, person: &str) -> Option<Profile> {
        self.profiles.lock().expect("profiles").friends.get(person).cloned()
    }

    pub async fn picture(&self, hash: &[u8]) -> Result<Option<Vec<u8>>, Error> {
        self.ground.store.get(&keys::picture(hash)).await
    }

    pub(crate) async fn heard_profile(&self, from: &str, name: String, avatar: Avatar) -> Option<BurrowEvent> {
        let person = PersonId::from_text(from)?;
        self.node.circle().friend(&person)?;
        let profile = Profile { name, avatar };
        self.node.note_profile(person, profile.name.clone(), profile.avatar.clone());
        let old = self.profiles.lock().expect("profiles").friends.insert(from.to_string(), profile.clone());
        if old.as_ref() == Some(&profile) {
            return None;
        }
        self.save_profiles();
        self.drop_picture_unless_used(old.as_ref().and_then(hash_of).map(<[u8]>::to_vec));
        if let Some(hash) = hash_of(&profile)
            && matches!(self.picture(hash).await, Ok(None))
        {
            let (node, ask) = (self.node.clone(), Message::PictureAsk { hash: hash.to_vec() });
            tokio::spawn(async move { node.send(person, &ask).await });
        }
        Some(BurrowEvent::Profile { person: from.to_string(), profile })
    }

    pub(crate) async fn heard_picture(&self, from: &str, hash: Vec<u8>, bytes: Vec<u8>) -> Option<BurrowEvent> {
        let profile = self.profile_of(from)?;
        if hash_of(&profile) != Some(hash.as_slice()) || bytes.len() > MAX_PICTURE || picture_hash(&bytes) != hash {
            return None;
        }
        self.ground.store.later(&keys::picture(&hash), bytes, StorageKind::State);
        Some(BurrowEvent::Profile { person: from.to_string(), profile })
    }

    pub(crate) fn answer_picture(self: &Arc<Self>, from: &str, hash: Vec<u8>) {
        let own = self.own_profile();
        let (Some(own), Some(person)) = (own, PersonId::from_text(from)) else { return };
        if hash_of(&own) != Some(hash.as_slice()) {
            return;
        }
        let me = self.clone();
        tokio::spawn(async move {
            if let Ok(Some(bytes)) = me.picture(&hash).await {
                let _ = me.node.send(person, &Message::Picture { hash, bytes }).await;
            }
        });
    }

    pub(crate) fn forget_profile(&self, person: &str) {
        let mut profiles = self.profiles.lock().expect("profiles");
        let gone = profiles.friends.remove(person);
        if let Some(id) = PersonId::from_text(person) {
            for device in self.devices_of(&id) {
                profiles.told.remove(&device.to_z32());
            }
        }
        drop(profiles);
        self.drop_picture_unless_used(gone.as_ref().and_then(hash_of).map(<[u8]>::to_vec));
        self.save_profiles();
    }

    fn devices_of(&self, person: &PersonId) -> Vec<iroh::EndpointId> {
        self.node.circle().friend(person).map(|f| f.list.devices().iter().map(|e| e.device.endpoint).collect()).unwrap_or_default()
    }

    pub(crate) fn tell_profile_if_due(self: &Arc<Self>, person: &str) {
        let (Some(own), Some(id)) = (self.own_profile(), PersonId::from_text(person)) else { return };
        let due = {
            let profiles = self.profiles.lock().expect("profiles");
            self.devices_of(&id).iter().any(|d| profiles.due(&own, &d.to_z32()))
        };
        if due {
            let (me, person) = (self.clone(), person.to_string());
            tokio::spawn(async move { me.tell_profile(&person).await });
        }
    }

    async fn tell_profile(&self, person: &str) {
        let Some(id) = PersonId::from_text(person) else { return };
        for device in self.devices_of(&id) {
            let key = device.to_z32();
            loop {
                let Some(own) = self.own_profile() else { return };
                {
                    let mut profiles = self.profiles.lock().expect("profiles");
                    if !profiles.due(&own, &key) {
                        break;
                    }
                    profiles.telling.insert(key.clone());
                }
                let message = Message::Profile { name: own.name.clone(), avatar: own.avatar.clone() };
                let told = self.node.send_device(id, device, &message).await.is_ok();
                let mut profiles = self.profiles.lock().expect("profiles");
                profiles.telling.remove(&key);
                if !told {
                    break;
                }
                profiles.told.insert(key.clone(), digest(&own));
                drop(profiles);
                self.save_profiles();
            }
        }
    }

    pub(crate) async fn take_synced(&self) -> Vec<BurrowEvent> {
        let mut events = Vec::new();
        for (person, name, avatar) in self.node.heard_profiles() {
            let text = person.to_text();
            let profile = Profile { name: name.clone(), avatar: avatar.clone() };
            if self.profile_of(&text).as_ref() != Some(&profile)
                && let Some(event) = self.heard_profile(&text, name, avatar).await
            {
                events.push(event);
            }
        }
        events.push(BurrowEvent::Synced);
        events
    }

    pub(crate) async fn tell_profiles(&self) {
        let friends: Vec<String> = self.node.circle().friends().map(|(p, _)| p.to_text()).collect();
        for person in friends {
            self.tell_profile(&person).await;
        }
    }
}
