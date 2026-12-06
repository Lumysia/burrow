use super::*;

pub(crate) const ANNOUNCE_FOR: u64 = 30 * 24 * 60 * 60;
const MAX_ANNOUNCING: usize = 8;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Recovering {
    pub(crate) key: [u8; 32],
    pub(crate) until: u64,
    pub(crate) statement: crate::Rollover,
    pub(crate) list: DeviceList,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Announce {
    pub(crate) key: [u8; 32],
    pub(crate) to: PersonId,
    pub(crate) until: u64,
}

impl Circle {
    pub(crate) fn recovery_key(&self) -> Option<[u8; 32]> {
        self.recovery.filter(|(person, _)| Some(*person) == self.me).map(|(_, key)| key)
    }

    pub(crate) fn hold_recovery_key(&mut self, person: PersonId, key: [u8; 32]) -> bool {
        if self.recovery == Some((person, key)) {
            return false;
        }
        self.recovery = Some((person, key));
        self.revision += 1;
        true
    }

    pub(crate) fn offered_recovery(&self) -> Option<(PersonId, [u8; 32])> {
        self.recovery
    }

    pub(crate) fn take_recovery(&mut self, offered: Option<(PersonId, [u8; 32])>) -> bool {
        match offered {
            Some((person, key)) if Some(person) == self.me && self.recovery != Some((person, key)) => {
                self.recovery = Some((person, key));
                true
            }
            _ => false,
        }
    }

    pub(crate) fn friend_recovery(&mut self, person: &PersonId, key: Option<[u8; 32]>) -> bool {
        let Some(friend) = self.friends.get_mut(person) else { return false };
        match key {
            Some(key) if friend.recovery != Some(key) => {
                friend.recovery = Some(key);
                self.revision += 1;
                true
            }
            _ => false,
        }
    }

    pub(crate) fn recovering_key(&self, now: u64) -> Option<[u8; 32]> {
        self.recovering.as_ref().filter(|r| r.until > now).map(|r| r.key)
    }

    pub(crate) fn announce(&mut self, key: [u8; 32], to: PersonId, now: u64) {
        self.announcing.retain(|a| a.until > now && a.key != key);
        if self.announcing.len() >= MAX_ANNOUNCING {
            self.announcing.remove(0);
        }
        self.announcing.push(Announce { key, to, until: now + ANNOUNCE_FOR });
        self.revision += 1;
    }

    pub(crate) fn take_announcements(&mut self, offered: Vec<Announce>, now: u64) -> bool {
        let mut changed = false;
        for announce in offered.into_iter().filter(|a| a.until > now && a.until <= now + ANNOUNCE_FOR + crate::identity::SKEW) {
            let room = self.announcing.len() < MAX_ANNOUNCING;
            match self.announcing.iter_mut().find(|known| known.key == announce.key) {
                Some(known) if known.until >= announce.until => {}
                Some(known) => {
                    *known = announce;
                    changed = true;
                }
                None if room => {
                    self.announcing.push(announce);
                    changed = true;
                }
                None => {}
            }
        }
        self.announcing.retain(|a| a.until > now);
        changed
    }

    pub(crate) fn announcements(&self, now: u64) -> Vec<Announce> {
        self.announcing.iter().filter(|a| a.until > now).cloned().collect()
    }
}
