use serde::{Deserialize, Serialize};

use super::{Circle, Stamp};
use crate::PersonId;
use crate::{Attachment, MAX_PICTURE, messages::Look};

pub(crate) const MAX_NAME: usize = 256;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct OwnProfile {
    stamp: Stamp,
    pub name: String,
    pub(crate) avatar: Look,
    pub picture: Option<Attachment>,
}

impl OwnProfile {
    pub fn picture_hash(&self) -> Option<Vec<u8>> {
        self.avatar.picture()
    }

    fn fits(&self) -> bool {
        let picture_fits = match (&self.avatar, &self.picture) {
            (Look::Picture { .. }, Some(picture)) => picture.size <= MAX_PICTURE as u64,
            (Look::Plain { .. }, None) => true,
            _ => false,
        };
        self.name.len() <= MAX_NAME && picture_fits
    }
}

impl Circle {
    pub fn own_profile(&self) -> Option<&OwnProfile> {
        self.profile.as_ref()
    }

    pub(crate) fn set_profile(&mut self, name: String, avatar: Look, picture: Option<Attachment>, now: u64) -> bool {
        let profile = OwnProfile { stamp: Stamp::after(now, self.profile.as_ref().map(|p| p.stamp)), name, avatar, picture };
        if !profile.fits() {
            return false;
        }
        self.profile = Some(profile);
        self.revision += 1;
        true
    }

    pub(crate) fn take_profile(&mut self, offered: Option<OwnProfile>, now: u64) -> bool {
        let Some(offered) = offered else { return false };
        let newer = self.profile.as_ref().is_none_or(|known| offered.stamp > known.stamp);
        if !newer || !offered.fits() || offered.stamp.at > now.saturating_add(crate::identity::SKEW) {
            return false;
        }
        self.profile = Some(offered);
        true
    }
}

impl Circle {
    pub(crate) fn rename_friend(&mut self, person: &PersonId, name: String, now: u64) -> bool {
        let Some(friend) = self.friends.get_mut(person) else { return false };
        if friend.name == name {
            return false;
        }
        friend.name = name;
        friend.stamp = Stamp::after(now, Some(friend.stamp));
        self.revision += 1;
        true
    }
}
