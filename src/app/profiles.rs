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

#[derive(Clone, Debug, uniffi::Enum)]
pub enum NewAvatar {
    Animal { name: String },
    Picture { bytes: Vec<u8> },
}

#[derive(Default, Serialize, Deserialize)]
pub(crate) struct Profiles {
    own: Option<Profile>,
    revision: u64,
    friends: BTreeMap<String, Profile>,
    told: BTreeMap<String, u64>,
    #[serde(skip)]
    telling: BTreeSet<String>,
}

fn hash_of(profile: &Profile) -> Option<&[u8]> {
    match &profile.avatar {
        Avatar::Picture { hash } => Some(hash),
        Avatar::Animal { .. } => None,
    }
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

    fn uses(&self, hash: &[u8]) -> bool {
        self.own.iter().chain(self.friends.values()).any(|p| hash_of(p) == Some(hash))
    }

    fn due(&self, person: &str) -> bool {
        self.own.is_some() && self.told.get(person).copied().unwrap_or(0) < self.revision && !self.telling.contains(person)
    }
}

impl App {
    fn save_profiles(&self) {
        let bytes = self.profiles.lock().expect("profiles").bytes();
        self.ground.store.later(keys::PROFILES, bytes, StorageKind::State);
    }

    async fn drop_picture_unless_used(&self, hash: Option<Vec<u8>>) {
        let Some(hash) = hash else { return };
        if !self.profiles.lock().expect("profiles").uses(&hash) {
            self.ground.store.later_delete(&keys::picture(&hash));
        }
    }

    pub async fn set_profile(self: &Arc<Self>, name: String, avatar: NewAvatar) -> Result<Profile, Error> {
        let avatar = match avatar {
            NewAvatar::Animal { name } => Avatar::Animal { name },
            NewAvatar::Picture { bytes } => {
                if bytes.len() > MAX_PICTURE {
                    return Err(Error::Refused(format!("a picture is at most {MAX_PICTURE} bytes")));
                }
                let hash = picture_hash(&bytes);
                self.ground.store.now(&keys::picture(&hash), bytes, StorageKind::State).await?;
                Avatar::Picture { hash }
            }
        };
        let profile = Profile { name, avatar };
        let old = {
            let mut profiles = self.profiles.lock().expect("profiles");
            profiles.revision += 1;
            profiles.own.replace(profile.clone())
        };
        self.drop_picture_unless_used(old.as_ref().and_then(hash_of).map(<[u8]>::to_vec)).await;
        let bytes = self.profiles.lock().expect("profiles").bytes();
        self.ground.store.now(keys::PROFILES, bytes, StorageKind::State).await?;
        let me = self.clone();
        tokio::spawn(async move { me.tell_profiles().await });
        Ok(profile)
    }

    pub fn own_profile(&self) -> Option<Profile> {
        self.profiles.lock().expect("profiles").own.clone()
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
        let old = self.profiles.lock().expect("profiles").friends.insert(from.to_string(), profile.clone());
        if old.as_ref() == Some(&profile) {
            return None;
        }
        self.save_profiles();
        self.drop_picture_unless_used(old.as_ref().and_then(hash_of).map(<[u8]>::to_vec)).await;
        if let Some(hash) = hash_of(&profile)
            && matches!(self.picture(hash).await, Ok(None))
        {
            let _ = self.node.send(person, &Message::PictureAsk { hash: hash.to_vec() }).await;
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
        profiles.told.remove(person);
        let unused = gone.as_ref().and_then(hash_of).filter(|h| !profiles.uses(h)).map(<[u8]>::to_vec);
        drop(profiles);
        if let Some(hash) = unused {
            self.ground.store.later_delete(&keys::picture(&hash));
        }
        self.save_profiles();
    }

    pub(crate) fn tell_profile_if_due(self: &Arc<Self>, person: &str) {
        if !self.profiles.lock().expect("profiles").due(person) {
            return;
        }
        let (me, person) = (self.clone(), person.to_string());
        tokio::spawn(async move { me.tell_profile(&person).await });
    }

    async fn tell_profile(&self, person: &str) {
        let Some(id) = PersonId::from_text(person) else { return };
        if self.node.circle().friend(&id).is_none() {
            return;
        }
        let (own, revision) = {
            let mut profiles = self.profiles.lock().expect("profiles");
            if !profiles.due(person) {
                return;
            }
            profiles.telling.insert(person.to_string());
            (profiles.own.clone(), profiles.revision)
        };
        let Some(own) = own else { return };
        let told = self.node.send(id, &Message::Profile { name: own.name, avatar: own.avatar }).await.is_ok();
        let mut profiles = self.profiles.lock().expect("profiles");
        profiles.telling.remove(person);
        if told {
            profiles.told.insert(person.to_string(), revision);
            drop(profiles);
            self.save_profiles();
        }
    }

    pub(crate) async fn tell_profiles(&self) {
        let friends: Vec<String> = self.node.circle().friends().map(|(p, _)| p.to_text()).collect();
        for person in friends {
            self.tell_profile(&person).await;
        }
    }
}
