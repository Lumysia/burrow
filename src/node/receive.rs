use super::*;

impl Node {
    pub(super) async fn rotate_receive_key(&self) {
        let device = self.shared.local().device;
        let own = self.own_list();
        let made = self.shared.change(|circle| {
            let friends: Vec<EndpointId> =
                circle.friends().flat_map(|(_, f)| f.list.devices().iter().map(|e| e.device.endpoint).collect::<Vec<_>>()).collect();
            circle.receive.keep_only(|d| friends.contains(d) || own.as_ref().is_some_and(|l| l.find(d).is_some()));
            circle.receive.rotate(&device, now())
        });
        let Some(key) = made else { return };
        for session in self.shared.open_sessions().into_iter().filter(|s| self.shared.member(s.peer())) {
            let _ = write(&session, &Wire::ReceiveKey(Box::new(key.clone()))).await;
        }
    }
}

pub(super) async fn send_receive_key(session: &Session, shared: &Shared) {
    let current = shared.circle.read().expect("circle").receive.current();
    if let Some(key) = current {
        let _ = write(session, &Wire::ReceiveKey(Box::new(key))).await;
    }
}
