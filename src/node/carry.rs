use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use super::*;
use crate::{
    Item,
    circle::{Page, notes::Notes},
    items::{Draft, MAX_CONTENT},
    records::PERIOD,
    seeds::{DropNotice, MAX_LIFE, tag},
};

pub(super) const OWN: u16 = 5;
const HAND_AGAIN: u64 = MAX_LIFE / 2;
const PART_BUDGET: usize = MAX_CONTENT - 1024;

#[derive(Serialize, Deserialize)]
enum Part {
    Page(Page),
    Notes(Box<Notes>),
}

#[derive(Default)]
pub(super) struct Carried {
    digest: [u8; 32],
    items: Vec<Item>,
    holders: BTreeMap<PersonId, ([u8; 32], u64, Vec<DropNotice>)>,
}

impl Shared {
    pub(super) fn own_tag(&self, day: u64) -> [u8; 32] {
        let finding = self.circle.read().expect("circle").finding().secret;
        tag(&blake3::derive_key("burrow own seed", &finding), day)
    }

    fn own_parts(&self) -> Vec<Part> {
        let circle = self.circle.read().expect("circle");
        let mut parts: Vec<Part> = circle.snapshot().into_iter().map(Part::Page).collect();
        parts.push(Part::Notes(Box::new(circle.notes().clone())));
        parts
    }

    fn carried_items(&self) -> ([u8; 32], Vec<Item>) {
        let Some(own) = self.local().list else { return ([0; 32], Vec::new()) };
        let local = self.local();
        let others: Vec<crate::DevicePublic> =
            own.devices().iter().filter(|e| e.device.endpoint != local.device.endpoint()).map(|e| e.device.clone()).collect();
        if others.is_empty() {
            return ([0; 32], Vec::new());
        }
        let parts = self.own_parts();
        let digest = *blake3::hash(&postcard::to_stdvec(&parts).expect("parts encode")).as_bytes();
        let mut carried = self.carried.lock().expect("carried");
        if carried.digest != digest {
            let me = own.person();
            let items = crate::messages::batches_within(parts, PART_BUDGET)
                .into_iter()
                .filter_map(|batch| {
                    let content = postcard::to_stdvec(&batch).expect("parts encode");
                    let draft = Draft { from: me, to: me, sent: now(), kind: OWN, content: &content };
                    Item::seal(&local.device, draft, &others).ok()
                })
                .collect();
            carried.digest = digest;
            carried.items = items;
        }
        (digest, carried.items.clone())
    }

    pub(super) async fn carry_own(&self, holder: PersonId, session: &Session) {
        if self.local().list.is_none_or(|list| list.person() == holder) {
            return;
        }
        let (digest, items) = self.carried_items();
        if items.is_empty() {
            return;
        }
        let today = now() / PERIOD;
        let old = {
            let carried = self.carried.lock().expect("carried");
            match carried.holders.get(&holder) {
                Some((given, at, _)) if *given == digest && now() < at.saturating_add(HAND_AGAIN) => return,
                Some((_, _, held)) => held.clone(),
                None => Vec::new(),
            }
        };
        if !old.is_empty() && write(session, &Wire::Drop(old)).await.is_err() {
            return;
        }
        let tag = self.own_tag(today);
        let mut held = Vec::new();
        for item in items {
            let id = item.id;
            if write(session, &Wire::Hold { tag, item: Box::new(item), blobs: Vec::new() }).await.is_err() {
                break;
            }
            held.push((tag, id));
        }
        self.carried.lock().expect("carried").holders.insert(holder, (digest, now(), held));
    }

    pub(super) fn take_own(&self, content: &[u8]) -> bool {
        let Some(parts) = crate::strict::<Vec<Part>>(content) else { return false };
        self.change_if(|circle| {
            let before = circle.revision();
            for part in parts {
                match part {
                    Part::Page(Page::Bonds(bonds)) => {
                        circle.merge_bonds(*bonds, now());
                    }
                    Part::Page(Page::Bonded(entries)) => circle.merge_bonded(entries, now()),
                    Part::Page(Page::Lists(_)) => {}
                    Part::Notes(notes) => {
                        circle.merge_notes(*notes, now());
                    }
                }
            }
            circle.revision() != before
        })
    }
}

impl Node {
    pub(super) fn carry_to_friends(self: &Arc<Self>) {
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        let node = self.clone();
        tokio::spawn(async move {
            for friend in friends {
                if let Some(session) = node.live(&friend) {
                    node.shared.carry_own(friend, &session).await;
                }
            }
        });
    }
}
