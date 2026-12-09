use super::*;
use crate::circle::sent::{Reach, SentMark};

impl Shared {
    pub(super) fn raise_sent(&self, marks: Vec<([u8; 16], SentMark)>) -> bool {
        if marks.is_empty() {
            return false;
        }
        let mut raised = Vec::new();
        self.change_if(|circle| {
            raised = circle.mark_sent(marks, now());
            !raised.is_empty()
        });
        if raised.is_empty() {
            return false;
        }
        if let Some(node) = self.node.get().and_then(std::sync::Weak::upgrade) {
            tokio::spawn(async move {
                for session in node.live_own() {
                    let _ = write(&session, &Wire::Sent(raised.clone())).await;
                }
            });
        }
        true
    }

    pub(super) fn delivered_to(&self, with: PersonId, ids: &[[u8; 16]]) -> bool {
        self.raise_sent(ids.iter().map(|id| (*id, SentMark { with, reach: Reach::Delivered, at: now() })).collect())
    }

    pub(super) fn held_for(&self, marks: impl IntoIterator<Item = ([u8; 16], PersonId)>) -> bool {
        self.raise_sent(marks.into_iter().map(|(id, with)| (id, SentMark { with, reach: Reach::Held, at: now() })).collect())
    }

    pub(super) fn held_by_own_device(&self, ids: &[[u8; 16]]) -> bool {
        let me = self.local().list.map(|list| list.person());
        let marks: Vec<([u8; 16], PersonId)> = {
            let circle = self.circle.read().expect("circle");
            ids.iter()
                .filter_map(|id| {
                    let with = circle.items.waiting_at(id).iter().find_map(|endpoint| self.owner(endpoint).filter(|p| Some(*p) != me))?;
                    Some((*id, with))
                })
                .collect()
        };
        self.held_for(marks)
    }

    pub(super) fn held_by_friend(&self, holder: PersonId, ids: &[[u8; 16]]) -> bool {
        let marks: Vec<([u8; 16], PersonId)> = {
            let circle = self.circle.read().expect("circle");
            let me = self.local().list.map(|list| list.person());
            ids.iter().filter_map(|id| Some((*id, circle.seeds.handed_to(id, &holder).filter(|to| Some(*to) != me)?))).collect()
        };
        self.held_for(marks)
    }

    pub(super) fn take_sent(&self, peer: &Peer, marks: Vec<([u8; 16], SentMark)>) -> bool {
        self.own_device(peer) && self.raise_sent(marks)
    }

    pub(super) fn sent_marks(&self) -> Vec<([u8; 16], SentMark)> {
        self.circle.read().expect("circle").sent_marks().iter().map(|(id, mark)| (*id, *mark)).collect()
    }

    fn here(&self) -> Option<Peer> {
        Some(Peer {
            device: self.local().device.public(),
            list: Some(self.local().list?),
            capabilities: crate::session::capabilities(),
            purpose: crate::session::Purpose::Friends,
            suite: crate::suite::SUITE_1,
            invited: false,
        })
    }

    pub(super) fn tell_reached(&self) {
        let (Some(node), Some(here)) = (self.node.get().and_then(std::sync::Weak::upgrade), self.here()) else { return };
        tokio::spawn(async move {
            let _ = node.sender.send((here, Message::Reached)).await;
        });
    }
}

impl Node {
    pub fn sent_reach(&self) -> Vec<(PersonId, Vec<u8>, bool)> {
        let circle = self.shared.circle.read().expect("circle");
        circle.sent_marks().iter().map(|(id, mark)| (mark.with, id.to_vec(), mark.reach == Reach::Delivered)).collect()
    }
}
