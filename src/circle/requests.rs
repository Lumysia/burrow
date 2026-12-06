use super::*;

const MAX_ASKS: usize = 64;
const MAX_ASKS_PER_TICKET: usize = 16;
const CLOSED_FOR: u64 = 30 * 24 * 60 * 60;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Asked {
    pub(crate) name: String,
    pub(crate) list: DeviceList,
    pub(crate) half: Keyed,
    pub(crate) recovery: Option<crate::RecoveryKey>,
    pub(crate) reply: [u8; 32],
    pub(crate) ticket: Option<[u8; 32]>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Pending {
    Incoming(Box<Asked>),
    Outgoing { half: Keyed, name: String, rejoin_of: Option<PersonId>, reply: [u8; 32] },
    Closed,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Ask {
    stamp: Stamp,
    pending: Pending,
}

impl Circle {
    pub(crate) fn asked_by(&mut self, person: PersonId, asked: Asked, now: u64) -> bool {
        if self.friends.contains_key(&person) {
            return false;
        }
        let before = self.asks.get(&person);
        if before.is_some_and(|ask| matches!(&ask.pending, Pending::Incoming(known) if known.half == asked.half)) {
            return false;
        }
        let before = before.map(|ask| ask.stamp);
        let through_ticket =
            |ask: &Ask| matches!(&ask.pending, Pending::Incoming(open) if open.ticket.is_some() && open.ticket == asked.ticket);
        if before.is_none() && asked.ticket.is_some() && self.asks.values().filter(|ask| through_ticket(ask)).count() >= MAX_ASKS_PER_TICKET
        {
            return false;
        }
        if before.is_none() && self.asks.len() >= MAX_ASKS && !self.prune_asks(now) {
            return false;
        }
        let stamp = Stamp::after(now, before);
        self.asks.insert(person, Ask { stamp, pending: Pending::Incoming(Box::new(asked)) });
        self.revision += 1;
        true
    }

    pub(crate) fn asking(&mut self, person: PersonId, half: Keyed, name: String, rejoin_of: Option<PersonId>, now: u64) -> [u8; 32] {
        let before = self.asks.get(&person).map(|ask| ask.stamp);
        if before.is_none() && self.asks.len() >= MAX_ASKS {
            self.prune_asks(now);
        }
        let reply = crate::suite::random();
        self.asks.insert(person, Ask { stamp: Stamp::after(now, before), pending: Pending::Outgoing { half, name, rejoin_of, reply } });
        self.revision += 1;
        reply
    }

    pub(crate) fn replies(&self) -> Vec<[u8; 32]> {
        self.asks
            .values()
            .filter_map(|ask| match &ask.pending {
                Pending::Outgoing { reply, .. } => Some(*reply),
                _ => None,
            })
            .collect()
    }

    pub(crate) fn owe_welcome(&mut self, person: PersonId, reply: [u8; 32]) {
        self.welcomes.insert(person, reply);
    }

    pub(crate) fn welcomes(&self) -> Vec<PersonId> {
        self.welcomes.keys().copied().collect()
    }

    pub(crate) fn welcome_reply(&self, person: &PersonId) -> Option<[u8; 32]> {
        self.welcomes.get(person).copied()
    }

    pub(crate) fn welcomed(&mut self, person: &PersonId) -> bool {
        self.welcomes.remove(person).is_some()
    }

    fn close_ask(&mut self, person: &PersonId, now: u64) -> Option<Pending> {
        let ask = self.asks.get_mut(person)?;
        let pending = std::mem::replace(&mut ask.pending, Pending::Closed);
        ask.stamp = Stamp::after(now, Some(ask.stamp));
        self.revision += 1;
        Some(pending)
    }

    pub(crate) fn answer_ask(&mut self, person: &PersonId, now: u64) -> Option<Asked> {
        if !matches!(self.asks.get(person).map(|ask| &ask.pending), Some(Pending::Incoming(_))) {
            return None;
        }
        match self.close_ask(person, now)? {
            Pending::Incoming(asked) => Some(*asked),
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
            Pending::Outgoing { half, name, rejoin_of, .. } => Some((half, name, rejoin_of)),
            _ => None,
        }
    }

    pub fn sent_requests(&self) -> Vec<(PersonId, u64)> {
        self.asks
            .iter()
            .filter(|(person, ask)| !self.friends.contains_key(person) && matches!(ask.pending, Pending::Outgoing { .. }))
            .map(|(person, ask)| (*person, ask.stamp.at))
            .collect()
    }

    pub(crate) fn has_asked(&self, person: &PersonId) -> bool {
        matches!(self.asks.get(person).map(|ask| &ask.pending), Some(Pending::Outgoing { .. }))
    }

    pub fn requests(&self) -> Vec<(PersonId, String)> {
        self.asks
            .iter()
            .filter(|(person, _)| !self.friends.contains_key(person))
            .filter_map(|(person, ask)| match &ask.pending {
                Pending::Incoming(asked) => Some((*person, asked.name.clone())),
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
            if let Pending::Incoming(asked) = &ask.pending
                && (asked.list.person() != person || asked.list.verify().is_err())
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
