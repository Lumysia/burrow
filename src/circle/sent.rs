use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use super::Circle;
use crate::PersonId;

pub(crate) const MAX_SENT_MARKS: usize = 256;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub(crate) enum Reach {
    Held,
    Delivered,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SentMark {
    pub(crate) with: PersonId,
    pub(crate) reach: Reach,
    pub(crate) at: u64,
}

pub(crate) type SentMarks = BTreeMap<[u8; 16], SentMark>;

impl Circle {
    pub(crate) fn sent_marks(&self) -> &SentMarks {
        &self.sent
    }

    pub(crate) fn mark_sent(&mut self, marks: Vec<([u8; 16], SentMark)>, now: u64) -> Vec<([u8; 16], SentMark)> {
        let mut raised = Vec::new();
        for (id, mark) in marks {
            if mark.at > now.saturating_add(crate::identity::SKEW) || self.sent.get(&id).is_some_and(|known| known.reach >= mark.reach) {
                continue;
            }
            self.sent.insert(id, mark);
            raised.push((id, mark));
        }
        while self.sent.len() > MAX_SENT_MARKS {
            let Some(oldest) = self.sent.iter().min_by_key(|(_, mark)| mark.at).map(|(id, _)| *id) else { break };
            self.sent.remove(&oldest);
            raised.retain(|(id, _)| *id != oldest);
        }
        if !raised.is_empty() {
            self.revision += 1;
        }
        raised
    }
}
