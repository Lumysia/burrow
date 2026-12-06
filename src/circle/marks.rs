use serde::{Deserialize, Serialize};

use super::{Circle, Stamp};
use crate::PersonId;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Mark {
    stamp: Stamp,
    pub blocked: bool,
    pub muted: bool,
}

impl Circle {
    pub fn blocked(&self, person: &PersonId) -> bool {
        self.marks.get(person).is_some_and(|m| m.blocked)
    }

    pub fn muted(&self, person: &PersonId) -> bool {
        self.marks.get(person).is_some_and(|m| m.muted)
    }

    pub fn marks(&self) -> Vec<(PersonId, Mark)> {
        self.marks.iter().filter(|(_, m)| m.blocked || m.muted).map(|(p, m)| (*p, *m)).collect()
    }

    pub(crate) fn mark(&mut self, person: PersonId, blocked: bool, muted: bool, now: u64) -> bool {
        let before = self.marks.get(&person).copied();
        if before.is_some_and(|m| m.blocked == blocked && m.muted == muted) {
            return false;
        }
        self.marks.insert(person, Mark { stamp: Stamp::after(now, before.map(|m| m.stamp)), blocked, muted });
        if blocked {
            let _ = self.answer_ask(&person, now);
        }
        self.revision += 1;
        true
    }

    pub(super) fn all_marks(&self) -> Vec<(PersonId, Mark)> {
        self.marks.iter().map(|(p, m)| (*p, *m)).collect()
    }

    pub(super) fn merge_marks(&mut self, offered: Vec<(PersonId, Mark)>, now: u64) -> bool {
        let mut changed = false;
        for (person, mark) in offered {
            if mark.stamp.at > now.saturating_add(crate::identity::SKEW) || self.marks.get(&person).is_some_and(|m| m.stamp >= mark.stamp) {
                continue;
            }
            self.marks.insert(person, mark);
            if mark.blocked {
                let _ = self.answer_ask(&person, now);
            }
            changed = true;
        }
        changed
    }
}
