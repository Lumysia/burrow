use super::*;

const ASK_WAIT: Duration = Duration::from_secs(8);

pub(crate) fn room_ask(secret: &[u8; 32]) -> [u8; 32] {
    blake3::derive_key("burrow room ask", secret)
}

impl Shared {
    pub(super) fn knows(&self, peer: &Peer) -> bool {
        self.own_device(peer) || peer.person().is_some_and(|p| self.circle.read().expect("circle").knows(&p, &peer.device))
    }

    pub(super) fn room_answered(&self, peer: &Peer, ask: [u8; 32], host: EndpointAddr) {
        if self.knows(peer) {
            let _ = self.room_answers.send((ask, host));
        }
    }
}

impl Node {
    pub(super) async fn room_offer(&self, ask: &[u8; 32]) -> Option<EndpointAddr> {
        let host = self.shared.offered_rooms.lock().expect("offered rooms").get(ask).copied()?;
        let Some(host) = host else { return Some(self.addr()) };
        let known = self.endpoint.remote_info(host).await;
        let addrs = known.into_iter().flat_map(|info| info.into_addrs()).map(|info| info.into_addr()).collect();
        Some(EndpointAddr { id: host, addrs })
    }

    pub(crate) fn offer_room(&self, secret: &[u8; 32], host: Option<EndpointId>) {
        self.shared.offered_rooms.lock().expect("offered rooms").insert(room_ask(secret), host);
    }

    pub(crate) fn withdraw_room(&self, secret: &[u8; 32]) {
        self.shared.offered_rooms.lock().expect("offered rooms").remove(&room_ask(secret));
    }

    pub(super) async fn ask_for_room(&self, ask: [u8; 32]) -> Option<EndpointAddr> {
        let mut answers = self.shared.room_answers.subscribe();
        let asked: Vec<Arc<Session>> = self.shared.open_sessions().into_iter().filter(|s| self.shared.knows(s.peer())).collect();
        if asked.is_empty() {
            return None;
        }
        for session in asked {
            tokio::spawn(async move { write(&session, &Wire::RoomAsk(ask)).await });
        }
        let answered = async {
            loop {
                match answers.recv().await {
                    Ok((answered, host)) if answered == ask => return Some(host),
                    Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                    Err(_) => return None,
                }
            }
        };
        tokio::time::timeout(ASK_WAIT, answered).await.ok().flatten()
    }
}
