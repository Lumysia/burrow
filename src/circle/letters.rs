use super::*;

impl Circle {
    pub(crate) fn queue_letter(&mut self, person: &PersonId, body: Vec<u8>, now: u64) -> Option<Vec<Letter>> {
        let friend = self.friends.get_mut(person)?;
        friend.outbox.push(Letter { number: friend.next_letter, sent: now, body });
        friend.next_letter += 1;
        let extra = friend.outbox.len().saturating_sub(LETTERS);
        friend.outbox.drain(..extra);
        Some(friend.outbox.clone())
    }

    pub(crate) fn withdraw_letter(&mut self, person: &PersonId, id: &[u8; 16]) -> Option<Vec<Letter>> {
        let friend = self.friends.get_mut(person)?;
        let before = friend.outbox.len();
        friend.outbox.retain(|l| crate::letter_item(&l.body).is_none_or(|(item, _)| item != *id));
        (friend.outbox.len() != before).then(|| friend.outbox.clone())
    }

    pub(crate) fn outbox(&self, person: &PersonId) -> Vec<Letter> {
        self.friends.get(person).map(|f| f.outbox.clone()).unwrap_or_default()
    }

    pub(crate) fn outboxes(&self) -> Vec<(PersonId, [u8; 32], Vec<Letter>)> {
        self.friends.iter().filter(|(_, f)| !f.outbox.is_empty()).filter_map(|(p, f)| Some((*p, self.pair(p)?, f.outbox.clone()))).collect()
    }

    pub(crate) fn receive_letters(&self, person: &PersonId, from: iroh::EndpointId, letters: Vec<Letter>) -> Vec<Letter> {
        let Some(friend) = self.friends.get(person) else {
            return Vec::new();
        };
        if friend.list.find(&from).is_none() {
            return Vec::new();
        }
        let seen = friend.seen.get(&from);
        letters.into_iter().filter(|l| seen.is_none_or(|seen| !seen.contains(&l.number))).collect()
    }

    pub(crate) fn keep_letter(&mut self, person: &PersonId, from: iroh::EndpointId, number: u64) -> bool {
        let Some(friend) = self.friends.get_mut(person) else { return false };
        if friend.list.find(&from).is_none() {
            return false;
        }
        let list = &friend.list;
        friend.seen.retain(|device, _| list.find(device).is_some());
        friend.ack_due.retain(|device, _| list.find(device).is_some());
        let seen = friend.seen.entry(from).or_default();
        if !seen.insert(number) {
            return false;
        }
        while seen.len() > SEEN {
            seen.pop_first();
        }
        let due = friend.ack_due.entry(from).or_default();
        *due = (*due).max(number);
        true
    }

    pub(crate) fn ack_due(&self, person: &PersonId) -> Vec<(iroh::EndpointId, u64)> {
        self.friends.get(person).map(|f| f.ack_due.iter().map(|(device, up_to)| (*device, *up_to)).collect()).unwrap_or_default()
    }

    pub(crate) fn acked_by_me(&mut self, person: &PersonId, device: &iroh::EndpointId, up_to: u64) {
        if let Some(friend) = self.friends.get_mut(person)
            && friend.ack_due.get(device) == Some(&up_to)
        {
            friend.ack_due.remove(device);
        }
    }

    pub(crate) fn acked(&mut self, person: &PersonId, up_to: u64) -> bool {
        let Some(friend) = self.friends.get_mut(person) else {
            return false;
        };
        let before = friend.outbox.len();
        friend.outbox.retain(|l| l.number > up_to);
        friend.outbox.len() != before
    }
}
