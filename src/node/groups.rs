use std::collections::HashMap;

use super::links::write;
use super::*;
use crate::groups::{Door, GroupId, GroupWire, MAX_GROUP_MESSAGE};

const HELLO_TIME: Duration = Duration::from_secs(10);

pub enum GroupIn {
    Met(Peer),
    Wire(Peer, GroupWire),
    Reachable(EndpointId),
}

pub(super) struct Hub {
    door: std::sync::RwLock<Door>,
    changed: tokio::sync::watch::Sender<u64>,
    sessions: std::sync::Mutex<HashMap<EndpointId, (GroupId, Arc<Session>)>>,
    sender: mpsc::Sender<GroupIn>,
    receiver: Mutex<mpsc::Receiver<GroupIn>>,
}

impl Hub {
    pub(super) fn new() -> Self {
        let (sender, receiver) = mpsc::channel(256);
        Self {
            door: std::sync::RwLock::default(),
            changed: tokio::sync::watch::Sender::new(0),
            sessions: std::sync::Mutex::default(),
            sender,
            receiver: Mutex::new(receiver),
        }
    }

    pub(super) fn reachable(&self, device: EndpointId) {
        if self.knows(&device) {
            let _ = self.sender.try_send(GroupIn::Reachable(device));
        }
    }

    pub(super) fn knows(&self, device: &EndpointId) -> bool {
        self.door.read().expect("door").members.contains_key(device)
    }

    pub(super) fn serves(&self, device: &EndpointId, blob: &[u8; 32]) -> bool {
        self.door.read().expect("door").serves(device, blob)
    }

    pub(super) fn holders(&self, blob: &[u8; 32]) -> Vec<(EndpointId, PersonId)> {
        self.door.read().expect("door").holders(blob)
    }

    pub(super) fn addresses(&self) -> Vec<[u8; 32]> {
        self.door.read().expect("door").addresses.values().filter_map(|secrets| secrets.first().copied()).collect()
    }

    pub(super) fn subscribe(&self) -> tokio::sync::watch::Receiver<u64> {
        self.changed.subscribe()
    }

    pub(super) async fn met(&self, session: &Session, friendly: bool) {
        let peer = session.peer().clone();
        let prekey = self.door.read().expect("door").prekey.clone();
        if friendly && let Some(prekey) = prekey {
            let _ = write(session, &Wire::Group(Box::new(GroupWire::Prekey(Box::new(prekey))))).await;
        }
        if self.knows(&peer.device.endpoint) {
            let _ = self.sender.send(GroupIn::Met(peer)).await;
        }
    }

    pub(super) async fn heard(&self, peer: &Peer, wire: GroupWire) {
        let _ = self.sender.send(GroupIn::Wire(peer.clone(), wire)).await;
    }
}

pub(super) fn admits(shared: &Shared, peer: &Peer) -> bool {
    peer.list.is_some() && shared.groups.knows(&peer.device.endpoint)
}

pub(super) async fn answer(session: Session, shared: Arc<Shared>) {
    let Ok(Ok(mut stream)) = tokio::time::timeout(HELLO_TIME, session.accept_uni()).await else { return };
    let Ok(bytes) = stream.read_all(MAX_MESSAGE).await else { return };
    let Some(Wire::Group(hello)) = Wire::decode(&bytes) else { return };
    let GroupWire::Hello { group, token } = *hello else { return };
    let device = session.remote();
    if !shared.groups.door.read().expect("door").admits(&device, &group, &token, &session.binding()) {
        tracing::debug!(target: "burrow", remote = %device, "refused a group session for a group not held here");
        session.close(REVOKED, b"not a member of this group");
        return;
    }
    serve(Arc::new(session), group, shared).await;
}

async fn serve(session: Arc<Session>, group: GroupId, shared: Arc<Shared>) {
    let device = session.remote();
    shared.groups.sessions.lock().expect("group sessions").insert(device, (group, session.clone()));
    shared.groups.met(&session, false).await;
    while let Ok(mut stream) = session.accept_uni().await {
        let Ok(bytes) = stream.read_all(MAX_GROUP_MESSAGE).await else { continue };
        let Some(Wire::Group(wire)) = Wire::decode(&bytes) else { continue };
        if wire.group() == Some(group) && shared.groups.knows(&device) {
            shared.groups.heard(session.peer(), *wire).await;
        }
    }
    let mut sessions = shared.groups.sessions.lock().expect("group sessions");
    if sessions.get(&device).is_some_and(|(_, held)| Arc::ptr_eq(held, &session)) {
        sessions.remove(&device);
    }
}

impl Node {
    pub fn set_group_door(&self, door: Door) {
        let gone: Vec<Arc<Session>> = {
            let mut sessions = self.shared.groups.sessions.lock().expect("group sessions");
            let gone: Vec<EndpointId> = sessions
                .iter()
                .filter(|(device, (group, _))| !door.members.get(*device).is_some_and(|groups| groups.contains(group)))
                .map(|(device, _)| *device)
                .collect();
            gone.iter().filter_map(|device| sessions.remove(device)).map(|(_, session)| session).collect()
        };
        for session in gone {
            session.close(REVOKED, b"no longer a member of this group");
        }
        *self.shared.groups.door.write().expect("door") = door;
        self.shared.groups.changed.send_modify(|revision| *revision += 1);
    }

    pub async fn next_group(&self) -> Option<GroupIn> {
        self.shared.groups.receiver.lock().await.recv().await
    }

    pub fn connected(&self, device: &EndpointId) -> bool {
        let open = |session: &Session| session.connection().close_reason().is_none();
        let grouped = self.shared.groups.sessions.lock().expect("group sessions").get(device).is_some_and(|(_, s)| open(s));
        grouped
            || self.shared.sessions.lock().expect("sessions").get(device).and_then(|live| live.session.upgrade()).is_some_and(|s| open(&s))
    }

    pub async fn send_group(&self, to: EndpointId, wire: &GroupWire, dial: bool) -> Result<(), Error> {
        let bytes = Wire::Group(Box::new(wire.clone())).encode().expect("a group message encodes");
        if let Some(session) = self.cached(&to, None).await {
            return super::links::send(&session, Some(&bytes)).await;
        }
        let grouped = self.shared.groups.sessions.lock().expect("group sessions").get(&to).cloned();
        if let Some((group, session)) = grouped
            && Some(group) == wire.group()
            && session.connection().close_reason().is_none()
        {
            return super::links::send(&session, Some(&bytes)).await;
        }
        if !dial {
            return Err(Error::Stream("not connected".into()));
        }
        if self.shared.known(&to) {
            let session = self.link(to.into(), None).await?;
            return super::links::send(&session, Some(&bytes)).await;
        }
        let group = wire.group().ok_or_else(|| Error::Stream("a prekey goes to friends only".into()))?;
        let session = self.dial_member(to, &group).await?;
        super::links::send(&session, Some(&bytes)).await
    }

    async fn dial_member(&self, to: EndpointId, group: &GroupId) -> Result<Arc<Session>, Error> {
        let session = match self.dial_once(to.into(), Purpose::Group).await {
            Ok(session) => session,
            Err(error) => {
                let secrets = self.shared.groups.door.read().expect("door").addresses.get(group).cloned().unwrap_or_default();
                let mut found = false;
                for secret in secrets {
                    if self.locate(&secret, &to).await {
                        found = true;
                        break;
                    }
                }
                if !found {
                    return Err(error);
                }
                self.dial_once(to.into(), Purpose::Group).await?
            }
        };
        let hello = self.shared.groups.door.read().expect("door").hello(group, &session.binding());
        let hello = hello.ok_or_else(|| Error::Stream("not in this group".into()))?;
        write(&session, &Wire::Group(Box::new(hello))).await?;
        let session = Arc::new(session);
        tokio::spawn(serve(session.clone(), *group, self.shared.clone()));
        Ok(session)
    }
}
