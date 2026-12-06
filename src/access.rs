use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

use crate::PersonId;

const MAX_PEOPLE: usize = 64;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Access(BTreeMap<[u8; 32], BTreeSet<PersonId>>);

impl Access {
    pub(crate) fn allow(&mut self, hash: [u8; 32], person: PersonId) {
        let people = self.0.entry(hash).or_default();
        if people.len() < MAX_PEOPLE {
            people.insert(person);
        }
    }

    pub(crate) fn allowed(&self, hash: &[u8; 32], person: &PersonId) -> bool {
        self.0.get(hash).is_some_and(|people| people.contains(person))
    }

    pub(crate) fn keep(&mut self, kept: &BTreeSet<[u8; 32]>) {
        self.0.retain(|hash, _| kept.contains(hash));
    }

    pub(crate) fn forget_person(&mut self, person: &PersonId) {
        for people in self.0.values_mut() {
            people.remove(person);
        }
        self.0.retain(|_, people| !people.is_empty());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Identity;

    #[test]
    fn only_people_let_in_for_a_hash_get_it() {
        let (a, b) = (Identity::generate().id(), Identity::generate().id());
        let mut access = Access::default();
        access.allow([1; 32], a);
        assert!(access.allowed(&[1; 32], &a) && !access.allowed(&[1; 32], &b) && !access.allowed(&[2; 32], &a));
        access.keep(&BTreeSet::new());
        assert!(!access.allowed(&[1; 32], &a), "gone with the blob");
        access.allow([3; 32], b);
        access.forget_person(&b);
        assert!(!access.allowed(&[3; 32], &b));
    }
}
