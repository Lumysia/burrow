use super::*;
use crate::circle::notes::{MAX_NICKNAME, MAX_SETTING};

impl Node {
    pub fn set_nickname(&self, person: PersonId, nickname: Option<String>) -> Result<(), Error> {
        let nickname = nickname.map(|n| n.trim().to_string()).filter(|n| !n.is_empty());
        if nickname.as_ref().is_some_and(|n| n.len() > MAX_NICKNAME) {
            return Err(Error::Refused(format!("a nickname is at most {MAX_NICKNAME} bytes")));
        }
        let favorite = self.favorite(&person);
        self.note(|circle| circle.note_friend(person, nickname, favorite, now()));
        Ok(())
    }

    pub fn set_favorite(&self, person: PersonId, favorite: bool) {
        let nickname = self.nickname(&person);
        self.note(|circle| circle.note_friend(person, nickname, favorite, now()));
    }

    pub fn nickname(&self, person: &PersonId) -> Option<String> {
        self.circle().notes().friends.get(person).and_then(|n| n.nickname.clone())
    }

    pub fn favorite(&self, person: &PersonId) -> bool {
        self.circle().notes().friends.get(person).is_some_and(|n| n.favorite)
    }

    pub fn set_setting(&self, key: &str, value: Option<String>) -> Result<(), Error> {
        if key.len() + value.as_ref().map_or(0, String::len) > MAX_SETTING || key.is_empty() {
            return Err(Error::Refused(format!("a setting is a non-empty key and value of at most {MAX_SETTING} bytes")));
        }
        if !self.circle().notes().settings.contains_key(key) && self.circle().notes().settings.len() >= crate::circle::notes::MAX_SETTINGS {
            return Err(Error::Refused("too many settings".into()));
        }
        self.note(|circle| circle.note_setting(key.to_string(), value, now()));
        Ok(())
    }

    pub fn setting(&self, key: &str) -> Option<String> {
        self.circle().notes().settings.get(key).and_then(|(_, v)| v.clone())
    }

    pub(crate) fn note_profile(&self, person: PersonId, name: String, avatar: crate::Avatar) {
        self.note(|circle| circle.note_profile(person, name, avatar, now()));
    }

    pub(crate) fn heard_profiles(&self) -> Vec<(PersonId, String, crate::Avatar)> {
        self.circle().notes().profiles.iter().map(|(p, h)| (*p, h.name.clone(), h.avatar.clone())).collect()
    }

    fn note(&self, change: impl FnOnce(&mut Circle) -> bool) {
        if self.shared.change_if(change) {
            let shared = self.shared.clone();
            tokio::spawn(async move { shared.tell_notes().await });
        }
    }
}

impl Shared {
    pub(super) async fn tell_notes(&self) {
        let notes = Wire::Notes(Box::new(self.circle.read().expect("circle").notes().clone()));
        let sessions: Vec<Arc<Session>> = {
            let sessions = self.sessions.lock().expect("sessions");
            sessions.values().filter_map(|live| live.session.upgrade()).filter(|s| s.connection().close_reason().is_none()).collect()
        };
        for session in sessions.into_iter().filter(|s| self.own_device(s.peer())) {
            let _ = write(&session, &notes).await;
        }
    }
}
