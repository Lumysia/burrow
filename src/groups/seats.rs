use std::collections::BTreeMap;

use iroh::EndpointId;
use serde::{Deserialize, Serialize};

use super::DeviceId;
use super::core::Core;
use super::entry::Person;
use crate::identity::{DeviceList, MAX_DEVICES, PersonId, Rollover};

pub const MAX_CHAIN: usize = 4;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct Cut {
    pub seat: PersonId,
    pub seen: BTreeMap<DeviceId, u64>,
}

impl Cut {
    pub fn new(seat: PersonId, seen: &[(DeviceId, u64)]) -> Option<Self> {
        (seen.len() <= MAX_DEVICES).then(|| Self { seat, seen: seen.iter().copied().collect() })
    }

    pub fn covers(&self, device: &DeviceId, number: u64) -> bool {
        number <= self.seen.get(device).copied().unwrap_or(0)
    }
}

impl Core {
    pub fn holder(&self, seat: &PersonId) -> PersonId {
        self.people.get(seat).map_or(*seat, DeviceList::person)
    }

    pub fn seat_of(&self, person: &PersonId) -> PersonId {
        self.best_seat(|list| list.person() == *person).unwrap_or(*person)
    }

    pub fn seat_of_device(&self, device: &EndpointId) -> Option<PersonId> {
        self.best_seat(|list| list.find(device).is_some())
    }

    fn best_seat(&self, fits: impl Fn(&DeviceList) -> bool) -> Option<PersonId> {
        let roles = self.roles();
        self.people.iter().filter(|(_, list)| fits(list)).map(|(seat, _)| *seat).max_by_key(|seat| roles.contains_key(seat))
    }

    fn history(&self, seat: &PersonId) -> Vec<PersonId> {
        match self.moves.get(seat) {
            Some(path) => path.clone(),
            None => self.people.get(seat).map(|list| vec![list.person()]).unwrap_or_default(),
        }
    }

    pub fn may_follow(&self, seat: &PersonId, chain: &[(Rollover, DeviceList)]) -> bool {
        let Some((first, _)) = chain.first() else { return true };
        !self.people.contains_key(seat) || self.history(seat).contains(&first.from())
    }

    pub fn follow(&mut self, seat: PersonId, chain: &[(Rollover, DeviceList)], person: &Person) -> Option<()> {
        let path = chain_path(chain)?;
        if path.last() != Some(&person.list.person()) || person.list.key() != chain.last()?.0.new_key() {
            return None;
        }
        let held = self.people.get(&seat)?.clone();
        let history = self.history(&seat);
        let known = &history[history.iter().position(|holder| *holder == path[0])?..];
        let shared = known.iter().zip(&path).take_while(|(known, path)| known == path).count();
        if shared == path.len() {
            return (shared == known.len()).then(|| self.take_list(seat, person))?;
        }
        if shared < known.len() {
            self.gone.extend(held.devices().iter().map(|entry| DeviceId::from(entry.device.endpoint)));
            self.people.remove(&seat);
            self.moves.insert(seat, history);
            return Some(());
        }
        self.take_bundles(person)?;
        let dropped = held.devices().iter().filter(|entry| person.list.find(&entry.device.endpoint).is_none());
        self.gone.extend(dropped.map(|entry| DeviceId::from(entry.device.endpoint)));
        self.people.insert(seat, person.list.clone());
        self.moves.insert(seat, history.into_iter().chain(path[shared..].iter().copied()).collect());
        Some(())
    }
}

fn chain_path(chain: &[(Rollover, DeviceList)]) -> Option<Vec<PersonId>> {
    if chain.is_empty() || chain.len() > MAX_CHAIN {
        return None;
    }
    let mut path = vec![chain[0].0.from()];
    for (statement, list) in chain {
        if statement.from() != *path.last()? || statement.verify().is_err() || list.verify().is_err() {
            return None;
        }
        if list.person() != statement.to() || list.key() != statement.new_key() {
            return None;
        }
        path.push(statement.to());
    }
    Some(path)
}
