use std::sync::{Arc, Weak};

use futures_lite::StreamExt;
use iroh::{EndpointAddr, EndpointId};
use n0_watcher::Watcher;

use super::{Node, Shared, links::write};
use crate::{RecordKey, gossip::Pointer, messages::Wire, session::Session};

impl Node {
    pub(super) async fn ask_friends(&self, keys: &[RecordKey], endpoint: &EndpointId) -> Option<EndpointAddr> {
        let sessions = self.shared.member_sessions();
        if sessions.is_empty() {
            return None;
        }
        let wanted = Wire::PointersWanted(keys.iter().map(RecordKey::public).collect());
        for session in sessions {
            let _ = write(&session, &wanted).await;
        }
        self.shared.gossip.wait(keys, endpoint).await
    }
}

impl Shared {
    pub(super) fn member_sessions(&self) -> Vec<Arc<Session>> {
        self.sessions.lock().expect("sessions").values().filter(|live| live.member).filter_map(|live| live.session.upgrade()).collect()
    }

    pub(super) fn own_pointer(&self) -> Option<Pointer> {
        let node = self.node.get()?.upgrade()?;
        node.own_list()?;
        let addr = node.addr();
        if addr.addrs.is_empty() {
            return None;
        }
        Pointer::own(&self.circle.read().expect("circle").finding().secret, &addr)
    }
}

pub(super) async fn share(session: &Session, shared: &Shared) {
    if let Some(pointer) = shared.own_pointer() {
        let _ = write(session, &Wire::Pointers(vec![pointer])).await;
    }
}

pub(super) async fn answer(session: &Session, shared: &Shared, wanted: &[[u8; 32]]) {
    let found = shared.gossip.answer(wanted);
    if !found.is_empty() {
        let _ = write(session, &Wire::Pointers(found)).await;
    }
}

pub(super) async fn spread(node: Weak<Node>) {
    let Some(mut addresses) = node.upgrade().map(|node| node.endpoint().watch_addr().stream()) else { return };
    while addresses.next().await.is_some() {
        let Some(node) = node.upgrade() else { return };
        let Some(pointer) = node.shared.own_pointer() else { continue };
        let sessions = node.shared.member_sessions();
        drop(node);
        for session in sessions {
            let _ = write(&session, &Wire::Pointers(vec![pointer.clone()])).await;
        }
    }
}
