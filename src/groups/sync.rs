use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

use super::state::Group;
use super::{DeviceId, Entry, GroupId};

pub const MAX_GAP: u64 = 4096;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(crate) struct DataFeed {
    high: u64,
    gaps: BTreeSet<u64>,
    floor: u64,
}

impl DataFeed {
    pub fn take(&mut self, number: u64) -> bool {
        if number <= self.floor {
            return false;
        }
        if number > self.high {
            if number - self.high > MAX_GAP {
                return false;
            }
            self.gaps.extend(self.high + 1..number);
            self.high = number;
            return true;
        }
        self.gaps.remove(&number)
    }

    pub fn unbroken(&self) -> u64 {
        self.gaps.first().map_or(self.high, |gap| gap - 1)
    }

    pub fn lose(&mut self, number: u64) {
        if number > self.floor && number <= self.high {
            self.gaps.insert(number);
        }
    }

    pub fn expire(&mut self, number: u64) {
        self.floor = self.floor.max(number);
        self.gaps = self.gaps.split_off(&(self.floor + 1));
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Have {
    pub group: GroupId,
    ops: Vec<(DeviceId, u64)>,
    data: Vec<(DeviceId, u64, Vec<u64>)>,
}

impl Have {
    pub fn new(group: GroupId) -> Self {
        Self { group, ops: Vec::new(), data: Vec::new() }
    }

    pub fn held_data(&self, device: &DeviceId, last: u64) -> Vec<u64> {
        let Some((_, high, gaps)) = self.data.iter().find(|(d, _, _)| d == device) else { return Vec::new() };
        (high.saturating_sub(last.saturating_sub(1)).max(1)..=*high).filter(|n| !gaps.contains(n)).collect()
    }
}

impl Group {
    pub fn have(&self) -> Have {
        let mut ops: BTreeMap<DeviceId, u64> = BTreeMap::new();
        for id in self.ops.keys() {
            let high = ops.entry(id.device).or_default();
            if id.seq == *high + 1 {
                *high = id.seq;
            }
        }
        Have {
            group: self.id(),
            ops: ops.into_iter().collect(),
            data: self
                .data_feeds
                .iter()
                .map(|(device, feed)| (*device, feed.high.max(feed.floor), feed.gaps.iter().copied().collect()))
                .collect(),
        }
    }

    pub fn wanted(&self, have: &Have) -> Vec<Entry> {
        if have.group != self.id() {
            return Vec::new();
        }
        let ops: BTreeMap<DeviceId, u64> = have.ops.iter().copied().collect();
        let data: BTreeMap<DeviceId, (u64, BTreeSet<u64>)> =
            have.data.iter().map(|(device, high, gaps)| (*device, (*high, gaps.iter().copied().collect()))).collect();
        let mut wanted: Vec<Entry> =
            self.ops.iter().filter(|(id, _)| id.seq > ops.get(&id.device).copied().unwrap_or(0)).map(|(_, entry)| entry.clone()).collect();
        wanted.extend(
            self.data
                .iter()
                .filter(|(id, _)| match data.get(&id.device) {
                    Some((high, gaps)) => id.number > *high || gaps.contains(&id.number),
                    None => true,
                })
                .map(|(_, entry)| entry.clone()),
        );
        wanted
    }
}
