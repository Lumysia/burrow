use super::*;

pub(crate) const ANNOUNCE_FOR: u64 = 30 * 24 * 60 * 60;
const MAX_ANNOUNCING: usize = 8;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Recovering {
    pub(crate) secret: crate::RecoverySecret,
    pub(crate) until: u64,
    pub(crate) statement: crate::Rollover,
    pub(crate) list: DeviceList,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Announce {
    pub(crate) secret: crate::RecoverySecret,
    pub(crate) to: PersonId,
    pub(crate) rollover: [u8; 32],
    pub(crate) until: u64,
}

impl Circle {
    pub(crate) fn recovery_key(&self) -> Option<crate::RecoveryKey> {
        self.recovery.filter(|(person, _)| Some(*person) == self.me).map(|(_, key)| key)
    }

    pub(crate) fn hold_recovery_key(&mut self, person: PersonId, key: crate::RecoveryKey) -> bool {
        if self.recovery == Some((person, key)) {
            return false;
        }
        self.recovery = Some((person, key));
        self.revision += 1;
        true
    }

    pub(crate) fn offered_recovery(&self) -> Option<(PersonId, crate::RecoveryKey)> {
        self.recovery
    }

    pub(crate) fn take_recovery(&mut self, offered: Option<(PersonId, crate::RecoveryKey)>) -> bool {
        match offered {
            Some((person, key)) if Some(person) == self.me && self.recovery != Some((person, key)) => {
                self.recovery = Some((person, key));
                true
            }
            _ => false,
        }
    }

    pub(crate) fn friend_recovery(&mut self, person: &PersonId, key: Option<crate::RecoveryKey>) -> bool {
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

    pub(crate) fn shown_as(&mut self, person: &PersonId, name: String) {
        if let Some(friend) = self.friends.get_mut(person) {
            friend.shown_as = name;
        }
    }

    pub(crate) fn recovering_now(&self, now: u64) -> bool {
        self.recovering.as_ref().is_some_and(|r| r.until > now)
    }

    pub(crate) fn announce(&mut self, secret: crate::RecoverySecret, to: PersonId, rollover: [u8; 32], now: u64) {
        self.announcing.retain(|a| a.until > now && a.secret != secret);
        if self.announcing.len() >= MAX_ANNOUNCING {
            self.announcing.remove(0);
        }
        self.announcing.push(Announce { secret, to, rollover, until: now + ANNOUNCE_FOR });
        self.revision += 1;
    }

    pub(crate) fn take_announcements(&mut self, offered: Vec<Announce>, now: u64) -> bool {
        let mut changed = false;
        for announce in offered.into_iter().filter(|a| a.until > now && a.until <= now + ANNOUNCE_FOR + crate::identity::SKEW) {
            let room = self.announcing.len() < MAX_ANNOUNCING;
            match self.announcing.iter_mut().find(|known| known.secret == announce.secret) {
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
