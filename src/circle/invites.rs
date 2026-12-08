use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

use super::{Circle, TICKET_LIFE};
use crate::PersonId;

pub(super) const MAX_TICKETS: usize = 64;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Ticket {
    pub(super) secret: [u8; 32],
    expires: u64,
    limit: Option<u32>,
    used: BTreeSet<PersonId>,
    revoked: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InviteState {
    pub id: String,
    pub secret: [u8; 32],
    pub expires: u64,
    pub limit: Option<u32>,
    pub used: u32,
}

pub fn invite_id(secret: &[u8; 32]) -> String {
    data_encoding::HEXLOWER.encode(&blake3::derive_key("burrow invite id", secret)[..8])
}

impl Ticket {
    fn open(&self, now: u64) -> bool {
        self.expires > now && !self.revoked && self.limit.is_none_or(|limit| (self.used.len() as u64) < u64::from(limit))
    }

    fn matches(&self, secret: &[u8; 32]) -> bool {
        bool::from(subtle::ConstantTimeEq::ct_eq(&self.secret[..], &secret[..]))
    }
}

impl Circle {
    fn keep_tickets(&mut self, now: u64) {
        self.tickets.retain(|t| t.expires > now);
        self.tickets.sort_by_key(|t| std::cmp::Reverse(t.expires));
        self.tickets.truncate(MAX_TICKETS);
    }

    pub(crate) fn live_ticket(&self, now: u64) -> Option<[u8; 32]> {
        let fresh = |t: &&Ticket| t.limit.is_none() && t.open(now) && t.expires > now.saturating_add(TICKET_LIFE / 2);
        self.tickets.iter().find(fresh).map(|t| t.secret)
    }

    pub(crate) fn ticket(&mut self, now: u64) -> [u8; 32] {
        self.keep_tickets(now);
        match self.live_ticket(now) {
            Some(secret) => secret,
            None => self.new_ticket(None, TICKET_LIFE, now),
        }
    }

    pub(crate) fn new_ticket(&mut self, limit: Option<u32>, life: u64, now: u64) -> [u8; 32] {
        let secret = crate::suite::random();
        let life = life.min(TICKET_LIFE);
        self.tickets.push(Ticket { secret, expires: now.saturating_add(life), limit, used: BTreeSet::new(), revoked: false });
        self.keep_tickets(now);
        self.revision += 1;
        secret
    }

    pub(crate) fn tickets(&self, now: u64) -> Vec<[u8; 32]> {
        self.tickets.iter().filter(|t| t.open(now)).map(|t| t.secret).collect()
    }

    pub(crate) fn use_ticket(&mut self, ticket: &[u8; 32], person: PersonId, now: u64) -> bool {
        let Some(found) = self.tickets.iter_mut().find(|t| t.matches(ticket)) else { return false };
        if found.used.contains(&person) {
            return found.expires > now && !found.revoked;
        }
        if !found.open(now) {
            return false;
        }
        if found.limit.is_some() {
            found.used.insert(person);
            self.revision += 1;
        }
        true
    }

    pub(crate) fn revoke_ticket(&mut self, id: &str) -> bool {
        let Some(found) = self.tickets.iter_mut().find(|t| !t.revoked && invite_id(&t.secret) == id) else { return false };
        found.revoked = true;
        self.revision += 1;
        true
    }

    pub fn invites(&self, now: u64) -> Vec<InviteState> {
        self.tickets
            .iter()
            .filter(|t| t.open(now))
            .map(|t| InviteState {
                id: invite_id(&t.secret),
                secret: t.secret,
                expires: t.expires,
                limit: t.limit,
                used: t.used.len() as u32,
            })
            .collect()
    }

    pub(super) fn merge_tickets(&mut self, offered: Vec<Ticket>, now: u64) -> bool {
        let mut changed = false;
        for ticket in offered.into_iter().filter(|t| t.expires > now) {
            match self.tickets.iter_mut().find(|t| t.matches(&ticket.secret)) {
                Some(known) => {
                    let before = (known.used.len(), known.revoked);
                    known.used.extend(ticket.used);
                    known.revoked |= ticket.revoked;
                    changed |= before != (known.used.len(), known.revoked);
                }
                None => {
                    self.tickets.push(ticket);
                    changed = true;
                }
            }
        }
        self.keep_tickets(now);
        changed
    }
}
