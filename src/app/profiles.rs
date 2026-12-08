use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    sync::Arc,
};

use serde::{Deserialize, Serialize};

use super::{
    App, BurrowEvent,
    storage::{StorageKind, Store, keys},
};
use crate::{Error, Fields, MAX_PICTURE, Message, PersonId, picture_hash};

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct Profile {
    pub name: String,
    pub picture: Option<Vec<u8>>,
    pub fields: HashMap<String, String>,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Stored {
    name: String,
    picture: Option<Vec<u8>>,
    fields: Fields,
}

impl From<&Profile> for Stored {
    fn from(p: &Profile) -> Self {
        Self { name: p.name.clone(), picture: p.picture.clone(), fields: p.fields.iter().map(|(k, v)| (k.clone(), v.clone())).collect() }
    }
}

impl From<Stored> for Profile {
    fn from(s: Stored) -> Self {
        Self { name: s.name, picture: s.picture, fields: s.fields.into_iter().collect() }
    }
}

#[derive(Default, Serialize, Deserialize)]
pub(crate) struct Profiles {
    friends: BTreeMap<String, Stored>,
    told: BTreeMap<String, [u8; 32]>,
    #[serde(skip)]
    telling: BTreeSet<String>,
}

fn digest(profile: &Profile) -> [u8; 32] {
    *blake3::hash(&postcard::to_stdvec(&Stored::from(profile)).expect("a profile encodes")).as_bytes()
}

impl Profiles {
    pub async fn load(store: &Store) -> Result<Self, Error> {
        match store.get(keys::PROFILES).await? {
            None => Ok(Self::default()),
            Some(bytes) => Ok(crate::strict(&bytes).unwrap_or_default()),
        }
    }

    fn bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(self).expect("profiles encode")
    }

    fn uses(&self, own: Option<&Profile>, hash: &[u8]) -> bool {
        own.and_then(|p| p.picture.as_deref())
            .into_iter()
            .chain(self.friends.values().filter_map(|p| p.picture.as_deref()))
            .any(|p| p == hash)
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

    pub async fn set_profile(self: &Arc<Self>, name: String, fields: HashMap<String, String>) -> Result<Profile, Error> {
        let fields: Fields = fields.into_iter().collect();
        crate::check_fields(&fields)?;
        let picture = self.node.own_profile().and_then(|p| Some((p.picture_hash()?, p.picture?)));
        self.node.set_own_profile(name, picture)?;
        self.node.set_own_fields(fields)?;
        self.save_now().await?;
        let me = self.clone();
        tokio::spawn(async move { me.tell_profiles().await });
        self.own_profile().ok_or_else(|| Error::Refused("this device has no person yet".into()))
    }

    pub async fn set_picture(self: &Arc<Self>, bytes: Option<Vec<u8>>) -> Result<Profile, Error> {
        let old = self.node.own_profile();
        let name = old.as_ref().map(|p| p.name.clone()).unwrap_or_default();
        let picture = match bytes {
            Some(bytes) => {
                if bytes.len() > MAX_PICTURE {
                    return Err(Error::Refused(format!("a picture is at most {MAX_PICTURE} bytes")));
                }
                let hash = picture_hash(&bytes);
                self.ground.store.now(&keys::picture(&hash), bytes.clone(), StorageKind::State).await?;
                Some((hash, self.node.attach(bytes, "picture".into(), "image".into()).await?))
            }
            None => None,
        };
        let kept = picture.as_ref().map(|(_, attachment)| attachment.clone());
        self.node.set_own_profile(name, picture)?;
        self.save_now().await?;
        if let Some(old) = old {
            self.let_go_of_own(&old, kept.as_ref()).await;
        }
        let me = self.clone();
        tokio::spawn(async move { me.tell_profiles().await });
        self.own_profile().ok_or_else(|| Error::Refused("this device has no person yet".into()))
    }

    async fn let_go_of_own(&self, old: &crate::OwnProfile, kept: Option<&crate::Attachment>) {
        if let Some(picture) = &old.picture
            && kept.is_none_or(|k| k.hash != picture.hash)
        {
            let _ = self.node.forget_attachment(picture).await;
        }
        if let Some(hash) = old.picture_hash() {
            self.drop_picture_unless_used(Some(hash));
        }
    }

    pub fn own_profile(&self) -> Option<Profile> {
        self.node.own_profile().map(|p| Profile {
            picture: p.picture_hash(),
            name: p.name,
            fields: self.node.own_fields().into_iter().collect(),
        })
    }

    pub(crate) async fn own_profile_changed(self: &Arc<Self>, before: Option<crate::OwnProfile>) {
        let Some(now) = self.node.own_profile() else { return };
        if let Some(before) = &before {
            self.let_go_of_own(before, now.picture.as_ref()).await;
        }
        if let (Some(picture), Some(hash)) = (&now.picture, now.picture_hash().as_ref())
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
        if let (Some(person), Some(profile)) = (self.node.person(), self.own_profile()) {
            self.emit(BurrowEvent::Profile { person: person.to_text(), profile });
        }
        self.tell_profiles().await;
    }

    pub fn profile_of(&self, person: &str) -> Option<Profile> {
        self.profiles.lock().expect("profiles").friends.get(person).cloned().map(Profile::from)
    }

    pub async fn picture(&self, hash: &[u8]) -> Result<Option<Vec<u8>>, Error> {
        self.ground.store.get(&keys::picture(hash)).await
    }

    pub(crate) async fn heard_profile(&self, from: &str, profile: Profile) -> Option<BurrowEvent> {
        let person = PersonId::from_text(from)?;
        self.node.circle().friend(&person)?;
        let stored = Stored::from(&profile);
        self.node.note_profile(person, stored.name.clone(), stored.picture.clone(), stored.fields.clone());
        let old = self.profiles.lock().expect("profiles").friends.insert(from.to_string(), stored.clone());
        if old.as_ref() == Some(&stored) {
            return None;
        }
        self.save_profiles();
        self.drop_picture_unless_used(old.and_then(|o| o.picture));
        if let Some(hash) = profile.picture.as_deref()
            && matches!(self.picture(hash).await, Ok(None))
        {
            let (node, ask) = (self.node.clone(), Message::PictureAsk { hash: hash.to_vec() });
            tokio::spawn(async move { node.send(person, &ask).await });
        }
        Some(BurrowEvent::Profile { person: from.to_string(), profile })
    }

    pub(crate) async fn heard_picture(&self, from: &str, hash: Vec<u8>, bytes: Vec<u8>) -> Option<BurrowEvent> {
        let profile = self.profile_of(from)?;
        if profile.picture.as_deref() != Some(hash.as_slice()) || bytes.len() > MAX_PICTURE || picture_hash(&bytes) != hash {
            return None;
        }
        self.ground.store.later(&keys::picture(&hash), bytes, StorageKind::State);
        Some(BurrowEvent::Profile { person: from.to_string(), profile })
    }

    pub(crate) fn answer_picture(self: &Arc<Self>, from: &str, hash: Vec<u8>) {
        let own = self.own_profile();
        let (Some(own), Some(person)) = (own, PersonId::from_text(from)) else { return };
        if own.picture.as_deref() != Some(hash.as_slice()) {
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
        self.drop_picture_unless_used(gone.and_then(|g| g.picture));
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
                let message = Message::Profile { name: own.name.clone(), picture: own.picture.clone(), fields: own.fields.clone() };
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
        for (person, name, picture, fields) in self.node.heard_profiles() {
            let text = person.to_text();
            let profile = Profile { name, picture, fields: fields.into_iter().collect() };
            if self.profile_of(&text).as_ref() != Some(&profile)
                && let Some(event) = self.heard_profile(&text, profile).await
            {
                events.push(event);
            }
        }
        if let (Some(me), Some(own)) = (self.node.person(), self.own_profile()) {
            let shown = match own.picture.as_deref() {
                Some(hash) => matches!(self.picture(hash).await, Ok(Some(_))),
                None => true,
            };
            if shown {
                events.push(BurrowEvent::Profile { person: me.to_text(), profile: own });
            }
        }
        self.tell_profiles().await;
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
