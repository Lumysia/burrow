use super::*;

impl Circle {
    pub(crate) fn start_rollover(&mut self, statement: Rollover, list: DeviceList) {
        self.keep_rollover(&statement, &list);
        if self.rollovers.iter().any(|p| p.statement == statement) {
            return;
        }
        if self.rollovers.len() >= PENDING_ROLLOVERS {
            self.rollovers.remove(0);
        }
        self.rollovers.push(PendingRollover { statement, list, followed: BTreeSet::new() });
    }

    pub(crate) fn moved_from(&self, person: &PersonId) -> bool {
        self.rollovers.iter().any(|p| p.statement.from() == *person)
    }

    pub(crate) fn own_rollovers(&self) -> Vec<(Rollover, DeviceList)> {
        self.rollovers.iter().map(|p| (p.statement.clone(), p.list.clone())).collect()
    }

    pub(crate) fn rollovers_for(&self, person: &PersonId) -> Vec<(Rollover, DeviceList)> {
        if !self.friends.contains_key(person) {
            return Vec::new();
        }
        self.rollovers.iter().filter(|p| !p.followed.contains(person)).map(|p| (p.statement.clone(), p.list.clone())).collect()
    }

    pub(crate) fn rollover_followed(&mut self, person: &PersonId, to: &PersonId) {
        let Some(reached) = self.rollovers.iter().position(|p| &p.statement.to() == to) else { return };
        for pending in &mut self.rollovers[..=reached] {
            pending.followed.insert(*person);
        }
        self.settle_rollovers();
    }

    pub(super) fn settle_rollovers(&mut self) {
        if self.joining.is_some() || self.friends.is_empty() {
            return;
        }
        let friends: BTreeSet<PersonId> = self.friends.keys().copied().collect();
        let done = self.rollovers.iter().take_while(|p| friends.is_subset(&p.followed)).count();
        self.rollovers.drain(..done);
    }

    pub(crate) fn take_rollovers(&mut self, offered: Vec<(Rollover, DeviceList, BTreeSet<PersonId>)>) -> bool {
        let Some(me) = self.me else { return false };
        let before = self.rollovers.clone();
        let mut known: Vec<PendingRollover> = std::mem::take(&mut self.rollovers);
        for (statement, list, followed) in offered {
            if statement.verify().is_err() || list.verify().is_err() || list.person() != statement.to() || list.key() != statement.new_key()
            {
                continue;
            }
            match known.iter_mut().find(|p| p.statement == statement) {
                Some(pending) => pending.followed.extend(followed),
                None => known.push(PendingRollover { statement, list, followed }),
            }
        }
        let mut chain = Vec::new();
        let mut to = me;
        while let Some(at) = known.iter().position(|p| p.statement.to() == to) {
            let link = known.swap_remove(at);
            to = link.statement.from();
            chain.push(link);
            if chain.len() >= PENDING_ROLLOVERS {
                break;
            }
        }
        chain.reverse();
        self.rollovers = chain;
        self.settle_rollovers();
        self.rollovers != before
    }

    pub(crate) fn waiting_for_rollover(&self) -> Vec<PersonId> {
        self.friends.keys().filter(|person| self.rollovers.iter().any(|p| !p.followed.contains(person))).copied().collect()
    }

    pub(crate) fn roll_over(&mut self, rollover: &Rollover, list: &DeviceList, now: u64) -> Result<PersonId, CryptoError> {
        let old = rollover.from();
        let friend = self.friends.get(&old).ok_or(CryptoError::Signature)?;
        rollover.follows(&friend.list, now)?;
        list.verify()?;
        if list.person() != rollover.to() || list.key() != rollover.new_key() {
            return Err(CryptoError::Signature);
        }
        let friend = Friend { list: list.clone(), finding: None, theirs: None, recovery: None, ..friend.clone() };
        self.friends.remove(&old);
        self.keep_rollover(rollover, list);
        self.moved.insert(old, rollover.to());
        self.friends.insert(rollover.to(), friend);
        self.revision += 1;
        Ok(rollover.to())
    }
}
