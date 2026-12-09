use super::*;
use crate::circle::notes::MAX_SETTING;

impl Node {
    pub fn set_friend_note(&self, person: PersonId, key: &str, value: Option<String>) -> Result<(), Error> {
        if key.is_empty() || key.len() + value.as_ref().map_or(0, String::len) > MAX_SETTING {
            return Err(Error::Refused(format!("a note is a non-empty key and value of at most {MAX_SETTING} bytes")));
        }
        let notes = self.circle().notes().friends.keys().filter(|(p, _)| *p == person).count();
        if notes >= crate::circle::notes::MAX_SETTINGS && !self.circle().notes().friends.contains_key(&(person, key.to_string())) {
            return Err(Error::Refused("too many notes on this friend".into()));
        }
        self.note(|circle| circle.note_friend(person, key.to_string(), value, now()));
        Ok(())
    }

    pub fn friend_notes(&self, person: &PersonId) -> std::collections::HashMap<String, String> {
        let circle = self.circle();
        circle
            .notes()
            .friends
            .iter()
            .filter(|((p, _), _)| p == person)
            .filter_map(|((_, k), (_, v))| Some((k.clone(), v.clone()?)))
            .collect()
    }

    pub fn set_own_fields(&self, fields: crate::Fields) -> Result<(), Error> {
        crate::check_fields(&fields)?;
        self.note(|circle| circle.note_fields(fields, now()));
        Ok(())
    }

    pub fn own_fields(&self) -> crate::Fields {
        self.circle().notes().fields.clone().map(|(_, f)| f).unwrap_or_default()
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

    pub(crate) fn note_profile(&self, person: PersonId, name: String, picture: Option<Vec<u8>>, fields: crate::Fields) {
        self.note(|circle| circle.note_profile(person, name, picture, fields, now()));
    }

    pub(crate) fn heard_profile(&self, person: &PersonId) -> Option<(String, Option<Vec<u8>>, crate::Fields)> {
        self.circle().notes().profiles.get(person).map(|h| (h.name.clone(), h.picture.clone(), h.fields.clone()))
    }

    pub(crate) fn heard_profiles(&self) -> Vec<(PersonId, String, Option<Vec<u8>>, crate::Fields)> {
        self.circle().notes().profiles.iter().map(|(p, h)| (*p, h.name.clone(), h.picture.clone(), h.fields.clone())).collect()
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
