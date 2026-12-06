use super::*;

const MAX_ASKS: usize = 64;
const CLOSED_FOR: u64 = 30 * 24 * 60 * 60;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Pending {
    Incoming { name: String, list: Box<DeviceList>, half: Keyed, recovery: Option<crate::RecoveryKey> },
    Outgoing { half: Keyed, name: String, rejoin_of: Option<PersonId> },
    Closed,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Ask {
    stamp: Stamp,
    pending: Pending,
}

impl Circle {
    pub(crate) fn asked_by(
        &mut self,
        person: PersonId,
        name: String,
        list: DeviceList,
        half: Keyed,
        recovery: Option<crate::RecoveryKey>,
        now: u64,
    ) -> bool {
        if self.friends.contains_key(&person) {
            return false;
        }
        let before = self.asks.get(&person);
        if before.is_some_and(|ask| matches!(&ask.pending, Pending::Incoming { half: known, .. } if *known == half)) {
            return false;
        }
        let before = before.map(|ask| ask.stamp);
        if before.is_none() && self.asks.len() >= MAX_ASKS && !self.prune_asks(now) {
            return false;
        }
        let stamp = Stamp::after(now, before);
        self.asks.insert(person, Ask { stamp, pending: Pending::Incoming { name, list: Box::new(list), half, recovery } });
        true
    }

    pub(crate) fn asking(&mut self, person: PersonId, half: Keyed, name: String, rejoin_of: Option<PersonId>, now: u64) {
        let before = self.asks.get(&person).map(|ask| ask.stamp);
        if before.is_none() && self.asks.len() >= MAX_ASKS {
            self.prune_asks(now);
        }
        self.asks.insert(person, Ask { stamp: Stamp::after(now, before), pending: Pending::Outgoing { half, name, rejoin_of } });
    }

    fn close_ask(&mut self, person: &PersonId, now: u64) -> Option<Pending> {
        let ask = self.asks.get_mut(person)?;
        let pending = std::mem::replace(&mut ask.pending, Pending::Closed);
        ask.stamp = Stamp::after(now, Some(ask.stamp));
        self.revision += 1;
        Some(pending)
    }

    pub(crate) fn answer_ask(&mut self, person: &PersonId, now: u64) -> Option<(String, DeviceList, Keyed, Option<crate::RecoveryKey>)> {
        if !matches!(self.asks.get(person).map(|ask| &ask.pending), Some(Pending::Incoming { .. })) {
            return None;
        }
        match self.close_ask(person, now)? {
            Pending::Incoming { name, list, half, recovery } => Some((name, *list, half, recovery)),
            _ => None,
        }
    }

    pub(crate) fn rejoin_of(&self, person: &PersonId) -> Option<PersonId> {
        match self.asks.get(person).map(|ask| &ask.pending) {
            Some(Pending::Outgoing { rejoin_of, .. }) => *rejoin_of,
            _ => None,
        }
    }

    pub(crate) fn answered(&mut self, person: &PersonId, now: u64) -> Option<(Keyed, String, Option<PersonId>)> {
        if !matches!(self.asks.get(person).map(|ask| &ask.pending), Some(Pending::Outgoing { .. })) {
            return None;
        }
        match self.close_ask(person, now)? {
            Pending::Outgoing { half, name, rejoin_of } => Some((half, name, rejoin_of)),
            _ => None,
        }
    }

    pub(crate) fn has_asked(&self, person: &PersonId) -> bool {
        matches!(self.asks.get(person).map(|ask| &ask.pending), Some(Pending::Outgoing { .. }))
    }

    pub fn requests(&self) -> Vec<(PersonId, String)> {
        self.asks
            .iter()
            .filter(|(person, _)| !self.friends.contains_key(person))
            .filter_map(|(person, ask)| match &ask.pending {
                Pending::Incoming { name, .. } => Some((*person, name.clone())),
                _ => None,
            })
            .collect()
    }

    pub(crate) fn asks(&self) -> Vec<(PersonId, Ask)> {
        self.asks.iter().map(|(person, ask)| (*person, ask.clone())).collect()
    }

    pub(crate) fn merge_asks(&mut self, asks: Vec<(PersonId, Ask)>, now: u64) -> bool {
        let mut changed = false;
        for (person, ask) in asks {
            if ask.stamp.at > now.saturating_add(crate::identity::SKEW) {
                continue;
            }
            if let Pending::Incoming { list, .. } = &ask.pending
                && (list.person() != person || list.verify().is_err())
            {
                continue;
            }
            if self.asks.get(&person).is_some_and(|known| known.stamp >= ask.stamp) {
                continue;
            }
            if !self.asks.contains_key(&person) && self.asks.len() >= MAX_ASKS && !self.prune_asks(now) {
                continue;
            }
            self.asks.insert(person, ask);
            changed = true;
        }
        changed
    }

    fn prune_asks(&mut self, now: u64) -> bool {
        let before = self.asks.len();
        let friends = &self.friends;
        self.asks
            .retain(|person, ask| !friends.contains_key(person) && !(ask.pending == Pending::Closed && ask.stamp.at + CLOSED_FOR < now));
        if self.asks.len() == before
            && let Some(oldest) =
                self.asks.iter().filter(|(_, ask)| ask.pending == Pending::Closed).min_by_key(|(_, ask)| ask.stamp).map(|(p, _)| *p)
        {
            self.asks.remove(&oldest);
        }
        self.asks.len() < before
    }
}
