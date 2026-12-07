use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU16, Ordering},
    },
    time::{Duration, Instant},
};

use futures_lite::StreamExt;
use iroh::{EndpointAddr, EndpointId, endpoint::ConnectionError};
use serde::{Deserialize, Serialize};
use subtle::ConstantTimeEq;
use tokio::{sync::mpsc, task::JoinSet};

mod guest;
mod paths;
mod public;

use guest::{pipe, send_control};
pub use paths::RoomPath;
pub(crate) use public::{Farewell, Public};

use crate::{
    DeviceList, Error, Node, PersonId,
    session::{Receiver, Sender, Session},
    suite::derive,
};

pub const KEEP_PLACE: Duration = Duration::from_secs(60);
pub const EVERYONE: u16 = u16::MAX;
pub const HOST: u16 = 0;
const RETRY_FIRST: Duration = Duration::from_millis(250);
const RETRY_MOST: Duration = Duration::from_secs(4);
const HELLO_TIME: Duration = Duration::from_secs(30);
pub const MAX_DATAGRAM: usize = 65535;
const MAX_CONTROL: usize = 64 * 1024;
const MAX_NAME: usize = 32;
const CLOSED: u32 = 16;
const DENIED: u32 = 17;
const KICKED: &[u8] = b"kicked by the host";

const UNI_CONTROL: u8 = 0;
const UNI_DATAGRAM: u8 = 1;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Member {
    pub slot: u16,
    pub person: PersonId,
    pub device: EndpointId,
    pub name: String,
    pub host: bool,
    pub connected: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RoomEvent {
    Joined { slot: u16, name: String },
    Back { slot: u16, name: String },
    Away { slot: u16, name: String },
    Left { slot: u16, name: String },
    Path { slot: u16, relayed: bool },
    Reconnecting { reason: String },
    Reconnected { after: Duration },
    Ended { reason: String },
}

#[derive(Serialize, Deserialize)]
enum Control {
    Hello { name: String, token: [u8; 32] },
    Roster { members: Vec<Member>, you: u16, token: [u8; 32], host: Option<Box<DeviceList>> },
    Open { to: u16 },
    Opened { from: u16 },
    Paths(Vec<RoomPath>),
}

pub(crate) fn record_key(secret: &[u8; 32]) -> crate::RecordKey {
    crate::RecordKey::derive("burrow room host", secret)
}

const PUBLISH_EVERY: Duration = Duration::from_secs(20 * 60);

fn encode(control: &Control) -> Vec<u8> {
    postcard::to_stdvec(control).expect("encodes")
}

struct Guest {
    person: PersonId,
    device: EndpointId,
    name: String,
    session: Option<Arc<Session>>,
    dropped: Option<Instant>,
}

struct Shared {
    hosting: bool,
    node: std::sync::Weak<Node>,
    list: Option<DeviceList>,
    secret: [u8; 32],
    name: String,
    me: Member,
    slot: AtomicU16,
    members: Mutex<Vec<Member>>,
    guests: Mutex<HashMap<u16, Guest>>,
    host: Mutex<Option<Arc<Session>>>,
    ended: AtomicBool,
    datagrams: mpsc::Sender<(u16, Vec<u8>)>,
    streams: mpsc::Sender<(u16, Sender, Receiver)>,
    events: mpsc::Sender<RoomEvent>,
    places: AtomicU16,
    kicked: Mutex<std::collections::HashSet<EndpointId>>,
    ignored: Mutex<std::collections::HashSet<EndpointId>>,
    host_paths: Mutex<Vec<RoomPath>>,
}

pub struct Room {
    shared: Arc<Shared>,
    node: Arc<Node>,
    tasks: Mutex<JoinSet<()>>,
    datagrams: tokio::sync::Mutex<mpsc::Receiver<(u16, Vec<u8>)>>,
    streams: tokio::sync::Mutex<mpsc::Receiver<(u16, Sender, Receiver)>>,
    events: tokio::sync::Mutex<mpsc::Receiver<RoomEvent>>,
    public: std::sync::OnceLock<Public>,
}

fn token(secret: &[u8; 32], session: &Session) -> [u8; 32] {
    derive(session.peer().suite, "room token", &[secret, &session.binding()])
}

fn host_token(secret: &[u8; 32], session: &Session) -> [u8; 32] {
    derive(session.peer().suite, "room host token", &[secret, &session.binding()])
}

fn clean(name: &str) -> String {
    name.trim().chars().take(MAX_NAME).collect()
}

impl Room {
    pub async fn host(node: Arc<Node>, name: String, secret: [u8; 32]) -> Result<Arc<Self>, Error> {
        Self::host_again(node, name, secret, Vec::new()).await
    }

    pub async fn host_again(node: Arc<Node>, name: String, secret: [u8; 32], places: Vec<Member>) -> Result<Arc<Self>, Error> {
        let room = Self::start(node.clone(), true, name, secret, HOST)?;
        {
            let mut guests = room.shared.guests.lock().expect("guests");
            for member in places.into_iter().filter(|m| m.slot != HOST && m.slot != EVERYONE) {
                let guest =
                    Guest { person: member.person, device: member.device, name: member.name, session: None, dropped: Some(Instant::now()) };
                guests.insert(member.slot, guest);
            }
        }
        let (sender, mut guests) = mpsc::channel::<Session>(16);
        node.take_rooms(Some(sender));
        let shared = room.shared.clone();
        let node_for_guests = node.clone();
        let mut tasks = room.tasks.lock().expect("tasks");
        tasks.spawn(async move {
            let mut links = JoinSet::new();
            while let Some(session) = guests.recv().await {
                let session = Arc::new(session);
                if !node_for_guests.guard(&session, None) {
                    session.close(DENIED, b"no longer a current device");
                    continue;
                }
                let shared = shared.clone();
                links.spawn(async move { shared.guest_link(session).await });
            }
        });
        let publisher = node.clone();
        tasks.spawn(async move {
            if !publisher.has_dht() {
                return;
            }
            loop {
                let _ = publisher.publish_room(&record_key(&secret)).await;
                tokio::time::sleep(crate::node::jittered(PUBLISH_EVERY)).await;
            }
        });
        tasks.spawn(room.shared.clone().share_paths());
        let shared = room.shared.clone();
        tasks.spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(1)).await;
                let expired: Vec<(u16, String)> = {
                    let mut guests = shared.guests.lock().expect("guests");
                    let gone: Vec<u16> =
                        guests.iter().filter(|(_, g)| g.dropped.is_some_and(|at| at.elapsed() >= KEEP_PLACE)).map(|(s, _)| *s).collect();
                    gone.iter().filter_map(|s| guests.remove(s).map(|g| (*s, g.name))).collect()
                };
                for (slot, name) in &expired {
                    shared.tell(RoomEvent::Left { slot: *slot, name: name.clone() });
                }
                if !expired.is_empty() {
                    shared.publish();
                }
            }
        });
        drop(tasks);
        Ok(room)
    }

    pub async fn join(node: Arc<Node>, host: impl Into<EndpointAddr>, name: String, secret: [u8; 32]) -> Result<Arc<Self>, Error> {
        let host = host.into();
        let session = Arc::new(node.dial_room(host.clone(), Some(&record_key(&secret))).await.map_err(|error| {
            Error::Handshake(format!("could not reach the host ({error}); it may be away, or not hosting with that secret"))
        })?);
        let room = Self::start(node.clone(), false, name, secret, EVERYONE)?;
        if let Err(unproven) = room.shared.prove(&session).await {
            session.close(DENIED, unproven.reason());
            return Err(Error::Handshake(String::from_utf8_lossy(unproven.reason()).into_owned()));
        }
        room.tasks.lock().expect("tasks").spawn(room.shared.clone().guest_side(node, host, session));
        Ok(room)
    }

    fn start(node: Arc<Node>, hosting: bool, name: String, secret: [u8; 32], slot: u16) -> Result<Arc<Self>, Error> {
        let person = node.person().ok_or_else(|| Error::Handshake("a room needs a person".into()))?;
        let name = clean(&name);
        let me = Member { slot, person, device: node.id(), name: name.clone(), host: hosting, connected: true };
        let (datagrams, datagrams_out) = mpsc::channel(1024);
        let (streams, streams_out) = mpsc::channel(64);
        let (events, events_out) = mpsc::channel(256);
        let shared = Arc::new(Shared {
            hosting,
            node: Arc::downgrade(&node),
            list: node.own_list(),
            secret,
            name,
            members: Mutex::new(vec![me.clone()]),
            me,
            slot: AtomicU16::new(slot),
            guests: Mutex::default(),
            host: Mutex::default(),
            ended: AtomicBool::new(false),
            datagrams,
            streams,
            events,
            places: AtomicU16::new(EVERYONE),
            kicked: Mutex::default(),
            ignored: Mutex::default(),
            host_paths: Mutex::default(),
        });
        Ok(Arc::new(Self {
            shared,
            node,
            tasks: Mutex::default(),
            datagrams: tokio::sync::Mutex::new(datagrams_out),
            streams: tokio::sync::Mutex::new(streams_out),
            events: tokio::sync::Mutex::new(events_out),
            public: std::sync::OnceLock::new(),
        }))
    }

    pub fn slot(&self) -> u16 {
        self.shared.slot.load(Ordering::Relaxed)
    }

    pub fn members(&self) -> Vec<Member> {
        if self.shared.hosting {
            return self.shared.roster();
        }
        let up = self.shared.host.lock().expect("host").as_ref().is_some_and(|s| s.connection().close_reason().is_none());
        let mine = self.slot();
        let mut members = self.shared.members.lock().expect("members").clone();
        for member in members.iter_mut().filter(|m| m.slot != mine) {
            member.connected &= up && !self.ended();
        }
        members
    }

    pub fn send_datagram(&self, to: u16, data: &[u8]) -> Result<(), Error> {
        if data.len() > MAX_DATAGRAM {
            return Err(Error::Stream("a datagram is too large".into()));
        }
        if to != EVERYONE && !self.members().iter().any(|m| m.slot == to && m.slot != self.slot()) {
            return Err(Error::Refused(format!("no other member in slot {to}")));
        }
        if !self.shared.hosting && !self.shared.host.lock().expect("host").as_ref().is_some_and(|s| s.connection().close_reason().is_none())
        {
            return Err(Error::Refused("the host is away; nothing was sent".into()));
        }
        let from = self.slot();
        self.shared.datagram(from, to, data, None);
        Ok(())
    }

    pub async fn next_datagram(&self) -> Option<(u16, Vec<u8>)> {
        self.datagrams.lock().await.recv().await
    }

    pub async fn open_stream(&self, to: u16) -> Result<(Sender, Receiver), Error> {
        let mine = self.slot();
        if to == mine || to == EVERYONE {
            return Err(Error::Stream("a stream goes to one other member".into()));
        }
        let (session, first) = if self.shared.hosting {
            (self.shared.session(to).ok_or_else(|| Error::Stream("no such member".into()))?, Control::Opened { from: HOST })
        } else {
            (self.shared.host.lock().expect("host").clone().ok_or_else(|| Error::Stream("not connected".into()))?, Control::Open { to })
        };
        let (mut send, receive) = session.open_bi().await?;
        send.send(&encode(&first)).await?;
        Ok((send, receive))
    }

    pub async fn next_stream(&self) -> Option<(u16, Sender, Receiver)> {
        self.streams.lock().await.recv().await
    }

    pub async fn next_event(&self) -> Option<RoomEvent> {
        self.events.lock().await.recv().await
    }

    pub fn ended(&self) -> bool {
        self.shared.ended.load(Ordering::Relaxed)
    }

    pub fn close(&self) {
        if self.shared.hosting {
            self.node.take_rooms(None);
        }
        self.tasks.lock().expect("tasks").abort_all();
        let mut sessions: Vec<_> = self.shared.guests.lock().expect("guests").values_mut().filter_map(|g| g.session.take()).collect();
        sessions.extend(self.shared.host.lock().expect("host").take());
        for session in sessions {
            session.close(CLOSED, b"room closed");
        }
        if let Some(public) = self.public.get() {
            public.end(&self.node);
        }
    }
}

impl Drop for Room {
    fn drop(&mut self) {
        self.close();
    }
}

impl Shared {
    fn tell(&self, event: RoomEvent) {
        let _ = self.events.try_send(event);
    }

    fn session(&self, slot: u16) -> Option<Arc<Session>> {
        self.guests.lock().expect("guests").get(&slot).and_then(|g| g.session.clone()).filter(|s| s.connection().close_reason().is_none())
    }

    fn roster(&self) -> Vec<Member> {
        let guests = self.guests.lock().expect("guests");
        let mut members = vec![self.me.clone()];
        let mut others: Vec<_> = guests
            .iter()
            .map(|(slot, g)| Member {
                slot: *slot,
                person: g.person,
                device: g.device,
                name: g.name.clone(),
                host: false,
                connected: g.session.as_ref().is_some_and(|s| s.connection().close_reason().is_none()),
            })
            .collect();
        others.sort_by_key(|m| m.slot);
        members.extend(others);
        members
    }

    fn publish(&self) {
        let members = self.roster();
        *self.members.lock().expect("members") = members.clone();
        let sessions: Vec<(u16, Arc<Session>)> =
            self.guests.lock().expect("guests").iter().filter_map(|(slot, g)| Some((*slot, g.session.clone()?))).collect();
        for (slot, session) in sessions {
            let token = host_token(&self.secret, &session);
            let host = self.list.clone().map(Box::new);
            send_control(session, Control::Roster { members: members.clone(), you: slot, token, host });
        }
    }

    fn datagram(&self, from: u16, to: u16, data: &[u8], came_from: Option<u16>) {
        let mine = self.slot.load(Ordering::Relaxed);
        if came_from.is_some() && (to == mine || to == EVERYONE) && !self.ignores(from) {
            let _ = self.datagrams.try_send((from, data.to_vec()));
        }
        if to == mine && came_from.is_some() {
            return;
        }
        let targets: Vec<(Arc<Session>, u16)> = if self.hosting {
            let guests = self.guests.lock().expect("guests");
            guests
                .iter()
                .filter(|(slot, _)| (to == EVERYONE || **slot == to) && Some(**slot) != came_from)
                .filter_map(|(_, g)| Some((g.session.clone()?, from)))
                .collect()
        } else if came_from.is_none() {
            self.host.lock().expect("host").clone().into_iter().map(|s| (s, to)).collect()
        } else {
            Vec::new()
        };
        for (session, slot) in targets {
            let packet = [[UNI_DATAGRAM].as_slice(), &slot.to_be_bytes(), data].concat();
            if session.max_datagram().is_some_and(|max| packet.len() - 1 <= max) {
                let _ = session.send_datagram(&packet[1..]);
            } else {
                tokio::spawn(async move {
                    if let Ok(mut stream) = session.open_uni().await
                        && stream.send(&packet).await.is_ok()
                    {
                        let _ = stream.finish().await;
                    }
                });
            }
        }
    }

    async fn guest_link(self: Arc<Self>, session: Arc<Session>) {
        let read = async { session.accept_uni().await?.read_all(MAX_CONTROL).await };
        let Ok(Ok(bytes)) = tokio::time::timeout(HELLO_TIME, read).await else {
            session.close(DENIED, b"no hello");
            return;
        };
        let Some((&UNI_CONTROL, rest)) = bytes.split_first() else { return };
        let Some(Control::Hello { name, token: theirs }) = crate::strict(rest) else { return };
        if !bool::from(theirs.ct_eq(&token(&self.secret, &session))) {
            session.close(DENIED, b"wrong room secret");
            return;
        }
        let name = clean(&name);
        let (person, device) = (session.peer().person().expect("the node only admits people"), session.remote());
        if self.kicked.lock().expect("kicked").contains(&device) {
            session.close(DENIED, KICKED);
            return;
        }
        let (slot, back) = {
            let mut guests = self.guests.lock().expect("guests");
            let kept = guests.iter().find(|(_, g)| g.device == device).map(|(s, _)| *s);
            let room = guests.len() + 1 < usize::from(self.places.load(Ordering::Relaxed));
            let Some(slot) = kept.or_else(|| (1..EVERYONE).find(|s| room && !guests.contains_key(s))) else {
                drop(guests);
                session.close(DENIED, b"the room is full");
                return;
            };
            if let Some(old) = guests.get(&slot).and_then(|g| g.session.clone()) {
                old.close(CLOSED, b"replaced");
            }
            guests.insert(slot, Guest { person, device, name: name.clone(), session: Some(session.clone()), dropped: None });
            (slot, kept.is_some())
        };
        self.tell(if back { RoomEvent::Back { slot, name: name.clone() } } else { RoomEvent::Joined { slot, name: name.clone() } });
        self.publish();
        self.carry(session.clone(), slot).await;
        let gone = {
            let mut guests = self.guests.lock().expect("guests");
            match guests.get_mut(&slot) {
                Some(guest) if guest.session.as_ref().is_some_and(|s| Arc::ptr_eq(s, &session)) => {
                    guest.session = None;
                    guest.dropped = Some(Instant::now());
                    true
                }
                _ => false,
            }
        };
        if gone {
            self.tell(RoomEvent::Away { slot, name });
            self.publish();
        }
    }

    async fn carry(self: &Arc<Self>, session: Arc<Session>, link: u16) {
        let datagrams = async {
            while let Ok(packet) = session.read_datagram().await {
                self.packet(link, &packet);
            }
        };
        let uni = async {
            while let Ok(mut stream) = session.accept_uni().await {
                let (shared, session) = (self.clone(), session.clone());
                tokio::spawn(async move {
                    let Ok(bytes) = stream.read_all(1 + 2 + MAX_DATAGRAM.max(MAX_CONTROL)).await else { return };
                    match bytes.split_first() {
                        Some((&UNI_DATAGRAM, packet)) => shared.packet(link, packet),
                        Some((&UNI_CONTROL, rest)) => {
                            if let Some(Control::Paths(paths)) = crate::strict(rest) {
                                if !shared.hosting && paths.len() < usize::from(EVERYONE) {
                                    *shared.host_paths.lock().expect("host paths") = paths;
                                }
                            } else if let Some(roster) = crate::strict(rest)
                                && !shared.hosting
                                && let Err(unproven) = shared.take_roster(roster, &session)
                            {
                                session.close(DENIED, unproven.reason());
                            }
                        }
                        _ => {}
                    }
                });
            }
        };
        let bi = async {
            while let Ok((send, mut receive)) = session.accept_bi().await {
                let shared = self.clone();
                tokio::spawn(async move {
                    let Ok(Some(first)) = receive.recv().await else { return };
                    match crate::strict(&first) {
                        Some(Control::Open { to }) if shared.hosting && to == HOST && !shared.ignores(link) => {
                            let _ = shared.streams.send((link, send, receive)).await;
                        }
                        Some(Control::Open { to }) if shared.hosting => {
                            let Some(other) = shared.session(to) else { return };
                            let Ok((mut out, back)) = other.open_bi().await else { return };
                            if out.send(&encode(&Control::Opened { from: link })).await.is_ok() {
                                tokio::join!(pipe(receive, out), pipe(back, send));
                            }
                        }
                        Some(Control::Opened { from }) if !shared.hosting && !shared.ignores(from) => {
                            let _ = shared.streams.send((from, send, receive)).await;
                        }
                        _ => {}
                    }
                });
            }
        };
        let paths = async {
            let mut paths = session.connection().paths_stream();
            let mut last = None;
            while let Some(list) = paths.next().await {
                let relayed = list.iter().find(|p| p.is_selected()).map(|p| p.is_relay());
                if let Some(relayed) = relayed
                    && Some(relayed) != last
                {
                    last = Some(relayed);
                    self.tell(RoomEvent::Path { slot: link, relayed });
                }
            }
        };
        tokio::join!(datagrams, uni, bi, paths);
    }

    fn packet(&self, link: u16, packet: &[u8]) {
        let Some((slot, data)) = packet.split_first_chunk::<2>() else { return };
        let slot = u16::from_be_bytes(*slot);
        if self.hosting {
            self.datagram(link, slot, data, Some(link));
        } else {
            self.datagram(slot, self.slot.load(Ordering::Relaxed), data, Some(HOST));
        }
    }
}

#[cfg(test)]
mod tests;
