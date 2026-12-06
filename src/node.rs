use std::{
    collections::HashMap,
    sync::{Arc, RwLock},
    time::Duration,
};

use futures_lite::StreamExt;
use iroh::address_lookup::MemoryLookup;
use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayMap, RelayMode, RelayUrl,
    endpoint::{ConnectOptions, IdleTimeout, IncomingAddr, QuicTransportConfig, presets},
};
use n0_watcher::Watcher;
use tokio::sync::{Mutex, mpsc};

use crate::{
    Circle, Device, DeviceEntry, DeviceList, Error, Identity, Invite, Letter, MAX_LETTER, PersonId, RecordKey, Records,
    circle::Seen,
    messages::{MAX_MESSAGE, Message, Wire},
    now,
    session::{ALPN, Local, Peer, Purpose, Session},
};

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Relays {
    #[default]
    Public,
    Own(Vec<String>),
    None,
}

#[derive(Clone, Debug)]
pub struct Settings {
    pub relays: Relays,
    pub dht: bool,
    pub bootstrap: Vec<String>,
}

impl Default for Settings {
    fn default() -> Self {
        Self { relays: Relays::Public, dht: true, bootstrap: Vec::new() }
    }
}

const HANDSHAKES: usize = 32;
const KNOWN_HANDSHAKES: usize = 16;
const STRANGER_TIME: Duration = Duration::from_secs(5);
const KNOWN_TIME: Duration = Duration::from_secs(15);
const RATE_PER_SOURCE: u32 = 30;
const RATE_WINDOW: Duration = Duration::from_secs(60);
const CONNECT_TIME: Duration = Duration::from_secs(10);
const GATE_TIME: Duration = Duration::from_secs(2);

const REPUBLISH: Duration = Duration::from_secs(45 * 60);
const HISTORY: usize = 64;

pub struct Node {
    endpoint: Endpoint,
    known: MemoryLookup,
    records: Option<Arc<Records>>,
    shared: Arc<Shared>,
    links: Mutex<HashMap<EndpointId, Arc<Session>>>,
    dialing: Mutex<HashMap<EndpointId, Arc<Mutex<()>>>>,
    changes: Mutex<tokio::sync::watch::Receiver<u64>>,
    messages: Mutex<mpsc::Receiver<(Peer, Message)>>,
    sender: mpsc::Sender<(Peer, Message)>,
}

struct Shared {
    local: RwLock<Local>,
    handshakes: tokio::sync::Semaphore,
    known_handshakes: tokio::sync::Semaphore,
    recent: std::sync::Mutex<HashMap<Source, (std::time::Instant, u32)>>,
    circle: RwLock<Circle>,
    history: RwLock<Vec<DeviceList>>,
    changes: tokio::sync::watch::Sender<u64>,
    heard: std::sync::Mutex<std::collections::VecDeque<u64>>,
    sessions: std::sync::Mutex<HashMap<EndpointId, std::sync::Weak<Session>>>,
    strangers: RwLock<HashMap<PersonId, DeviceList>>,
    asked: std::sync::Mutex<HashMap<PersonId, [u8; 32]>>,
    asking: std::sync::Mutex<HashMap<PersonId, Asking>>,
    rooms: std::sync::Mutex<Option<mpsc::Sender<Session>>>,
    linking: std::sync::Mutex<Option<mpsc::Sender<Session>>>,
}

struct Asking {
    name: String,
    list: DeviceList,
    pair: [u8; 32],
}

const MAX_STRANGERS: usize = 256;
const MAX_ASKING: usize = 64;
const HEARD: usize = 1024;

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Source {
    Ip(std::net::IpAddr),
    Endpoint(EndpointId),
}

impl Source {
    fn of(addr: &IncomingAddr) -> Option<Self> {
        match addr {
            IncomingAddr::Ip(addr) => Some(Self::Ip(match addr.ip().to_canonical() {
                std::net::IpAddr::V6(ip) => std::net::IpAddr::V6((u128::from(ip) & !0u128 << 64).into()),
                ip => ip,
            })),
            IncomingAddr::Relay { endpoint_id, .. } => Some(Self::Endpoint(*endpoint_id)),
            _ => None,
        }
    }
}

impl Shared {
    fn known(&self, endpoint: &EndpointId) -> bool {
        let own = self.local.read().expect("local").list.as_ref().is_some_and(|list| list.find(endpoint).is_some());
        own || self.circle.read().expect("circle").friends().any(|(_, friend)| friend.list.find(endpoint).is_some())
    }

    fn allowed(&self, from: Source) -> bool {
        let mut recent = self.recent.lock().expect("recent");
        let now = std::time::Instant::now();
        recent.retain(|_, (since, _)| now.duration_since(*since) < RATE_WINDOW);
        let (_, count) = recent.entry(from).or_insert((now, 0));
        *count += 1;
        *count <= RATE_PER_SOURCE
    }

    fn first_time(&self, id: u64) -> bool {
        let mut heard = self.heard.lock().expect("heard");
        if heard.contains(&id) {
            return false;
        }
        if heard.len() >= HEARD {
            heard.pop_front();
        }
        heard.push_back(id);
        true
    }

    fn local(&self) -> Local {
        self.local.read().expect("local").clone()
    }

    fn current(&self, peer: &Peer) -> bool {
        self.standing(peer).is_some()
    }

    fn whole(&self, peer: &Peer) -> bool {
        self.standing(peer) == Some(true)
    }

    fn standing(&self, peer: &Peer) -> Option<bool> {
        let Some(list) = &peer.list else {
            return None;
        };
        let seen = self.circle.write().expect("circle").see(list, &peer.device, now());
        match seen {
            Seen::Updated => {
                self.changes.send_modify(|count| *count += 1);
                return Some(true);
            }
            Seen::Current => return Some(true),
            Seen::Gap(_) => return Some(false),
            Seen::Stale => return None,
            Seen::Stranger => {}
        }
        let mut strangers = self.strangers.write().expect("strangers");
        match strangers.get(&list.person()) {
            Some(known) if known == list => Some(true),
            Some(known) if !list.follows(known, now()) => {
                known.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device).then_some(true)
            }
            _ => {
                if strangers.len() >= MAX_STRANGERS {
                    strangers.clear();
                }
                strangers.insert(list.person(), list.clone());
                Some(true)
            }
        }
    }

    fn change<R>(&self, f: impl FnOnce(&mut Circle) -> R) -> R {
        let result = f(&mut self.circle.write().expect("circle"));
        self.changes.send_modify(|count| *count += 1);
        result
    }

    fn lists_after(&self, after: u64) -> Vec<DeviceList> {
        self.history.read().expect("history").iter().filter(|l| l.version() > after).cloned().collect()
    }

    fn fill(&self, peer: &Peer, lists: Vec<DeviceList>) {
        let Some(presented) = &peer.list else { return };
        let between: Vec<DeviceList> =
            lists.into_iter().filter(|l| l.person() == presented.person() && l.version() < presented.version()).collect();
        let mut between = between;
        between.sort_by_key(DeviceList::version);
        let mut circle = self.circle.write().expect("circle");
        let Some(known) = circle.friend(&presented.person()).map(|f| f.list.version()) else { return };
        between.retain(|l| l.version() > known);
        if circle.extend(presented, &between, now()) {
            drop(circle);
            self.changes.send_modify(|count| *count += 1);
        }
    }

    fn take(&self, peer: &Peer, wire: Wire) -> Option<Message> {
        let person = peer.person()?;
        let list = peer.list.clone()?;
        match wire {
            Wire::Request { name, ticket, pair } => {
                if !self.circle.read().expect("circle").valid_ticket(&ticket, now()) {
                    return None;
                }
                let mut asking = self.asking.lock().expect("asking");
                if asking.len() >= MAX_ASKING && !asking.contains_key(&person) || asking.get(&person).is_some_and(|a| a.pair == pair) {
                    return None;
                }
                asking.insert(person, Asking { name: name.clone(), list, pair });
                Some(Message::Request { name })
            }
            Wire::Accept { name, finding } => {
                let pair = self.asked.lock().expect("asked").remove(&person)?;
                self.change(|circle| circle.add(name.clone(), list, Some(finding), pair));
                Some(Message::Accept { name })
            }
            Wire::Finding(finding) => {
                if self.circle.read().expect("circle").knows(&person, &peer.device) {
                    self.change(|circle| circle.learn_finding(&person, finding));
                }
                None
            }
            Wire::Message(Message::Decline) => self.asked.lock().expect("asked").remove(&person).map(|_| Message::Decline),
            Wire::Message(Message::Remove) => {
                let removed = self.change(|circle| {
                    let removed = circle.remove(&person);
                    if removed {
                        circle.rotate_finding();
                    }
                    removed
                });
                removed.then_some(Message::Remove)
            }
            Wire::Followed(to) => {
                self.change(|circle| circle.rollover_followed(&person, &to));
                None
            }
            Wire::Nothing
            | Wire::Lists(_)
            | Wire::ListsWanted { .. }
            | Wire::Letters(_)
            | Wire::LettersRead { .. }
            | Wire::Message(Message::Moved { .. } | Message::Request { .. } | Message::Accept { .. } | Message::Letter { .. }) => None,
            Wire::Message(message) => self.circle.read().expect("circle").knows(&person, &peer.device).then_some(message),
            Wire::Rollover(rollover) => {
                let (statement, list) = *rollover;
                let moved = self.change(|circle| circle.roll_over(&statement, &list, now())).ok()?;
                Some(Message::Moved { person: moved.to_text() })
            }
        }
    }
}

impl Node {
    pub async fn start(device: &Device, list: Option<DeviceList>, circle: Circle, settings: &Settings) -> Result<Arc<Self>, Error> {
        let known = MemoryLookup::new();
        let builder = Endpoint::builder(presets::Minimal)
            .secret_key(device.endpoint_secret().clone())
            .alpns(vec![ALPN.to_vec()])
            .relay_mode(relay_mode(&settings.relays)?)
            .address_lookup(known.clone());
        let records = match (settings.dht, settings.bootstrap.is_empty()) {
            (false, _) => None,
            (true, true) => Some(Arc::new(Records::start()?)),
            (true, false) => Some(Arc::new(Records::with_bootstrap(&settings.bootstrap)?)),
        };
        let endpoint = builder.bind().await?;
        let (sender, messages) = mpsc::channel(64);
        let shared = Arc::new(Shared {
            local: RwLock::new(Local { device: device.clone(), list: list.clone() }),
            handshakes: tokio::sync::Semaphore::new(HANDSHAKES),
            known_handshakes: tokio::sync::Semaphore::new(KNOWN_HANDSHAKES),
            recent: std::sync::Mutex::default(),
            history: RwLock::new(list.iter().cloned().collect()),
            changes: tokio::sync::watch::Sender::new(0),
            heard: std::sync::Mutex::default(),
            sessions: std::sync::Mutex::default(),
            circle: RwLock::new(circle),
            strangers: RwLock::default(),
            asked: std::sync::Mutex::default(),
            asking: std::sync::Mutex::default(),
            rooms: std::sync::Mutex::new(None),
            linking: std::sync::Mutex::new(None),
        });
        tokio::spawn(accept(endpoint.clone(), sender.clone(), shared.clone()));
        if let Some(records) = &records {
            tokio::spawn(publish(endpoint.clone(), records.clone(), shared.clone()));
        }
        let changes = Mutex::new(shared.changes.subscribe());
        let node = Arc::new(Self {
            endpoint,
            known,
            records,
            shared,
            links: Mutex::default(),
            dialing: Mutex::default(),
            changes,
            messages: Mutex::new(messages),
            sender,
        });
        tokio::spawn(upkeep(Arc::downgrade(&node)));
        Ok(node)
    }

    pub fn id(&self) -> EndpointId {
        self.endpoint.id()
    }

    pub fn addr(&self) -> EndpointAddr {
        self.endpoint.addr()
    }

    pub fn learn(&self, addr: EndpointAddr) {
        self.known.add_endpoint_info(addr);
    }

    pub fn person(&self) -> Option<PersonId> {
        self.shared.local.read().expect("local").list.as_ref().map(DeviceList::person)
    }

    pub fn circle(&self) -> Circle {
        self.shared.circle.read().expect("circle").clone()
    }

    pub async fn set_list(self: &Arc<Self>, list: DeviceList) {
        {
            let mut history = self.shared.history.write().expect("history");
            if history.last().is_some_and(|last| list.follows(last, now())) {
                history.push(list.clone());
                let extra = history.len().saturating_sub(HISTORY);
                history.drain(..extra);
            } else if history.last() != Some(&list) {
                *history = vec![list.clone()];
            }
        }
        self.shared.local.write().expect("local").list = Some(list);
        self.links.lock().await.clear();
        self.shared.sessions.lock().expect("sessions").clear();
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for person in friends {
            let node = self.clone();
            tokio::spawn(async move {
                let _ = node.reach(&person).await;
            });
        }
    }

    pub async fn roll_over(self: &Arc<Self>, from: &Identity, to: &Identity, devices: Vec<DeviceEntry>) -> Result<DeviceList, Error> {
        let old = self.own_list().ok_or_else(|| Error::Handshake("no device list".into()))?;
        if old.key() != &from.public() {
            return Err(Error::Handshake("not this person's identity".into()));
        }
        let list = to.list(devices);
        self.move_to(from.roll_over(to), list.clone()).await?;
        Ok(list)
    }

    pub(crate) async fn move_to(self: &Arc<Self>, statement: crate::Rollover, list: DeviceList) -> Result<(), Error> {
        let old = self.own_list().ok_or_else(|| Error::Handshake("no device list".into()))?;
        statement.follows(&old, now()).map_err(|_| Error::Handshake("not this person's rollover".into()))?;
        if list.person() != statement.to() || list.key() != statement.new_key() {
            return Err(Error::Handshake("a list of another person".into()));
        }
        self.shared.change(|circle| circle.start_rollover(statement, list.clone()));
        self.set_list(list).await;
        Ok(())
    }

    pub fn history(&self) -> Vec<DeviceList> {
        self.shared.history.read().expect("history").clone()
    }

    pub fn set_history(&self, lists: Vec<DeviceList>) {
        *self.shared.history.write().expect("history") = lists;
    }

    pub fn invite(&self) -> Option<Invite> {
        let person = self.person()?;
        let ticket = self.shared.change(|circle| circle.ticket(now()));
        Some(Invite { person, device: self.id(), ticket })
    }

    pub async fn next_circle(&self) -> Circle {
        let mut changes = self.changes.lock().await;
        let _ = changes.changed().await;
        changes.mark_unchanged();
        self.circle()
    }

    pub async fn request(&self, invite: &Invite, name: String) -> Result<(), Error> {
        let session = match self.link(invite.device.into(), Some(invite.person)).await {
            Ok(session) => session,
            Err(_) => {
                self.locate(&invite.ticket, &invite.device).await;
                self.link(invite.device.into(), Some(invite.person)).await?
            }
        };
        let pair = crate::suite::random();
        self.shared.asked.lock().expect("asked").insert(invite.person, pair);
        write(&session, &Wire::Request { name, ticket: invite.ticket, pair }).await
    }

    pub async fn accept(&self, person: PersonId, name: String) -> Result<(), Error> {
        let asking =
            self.shared.asking.lock().expect("asking").remove(&person).ok_or_else(|| Error::Stream("no request from them".into()))?;
        self.shared.change(|circle| circle.add(asking.name, asking.list, None, asking.pair));
        let finding = *self.shared.circle.read().expect("circle").finding();
        self.deliver(&person, &Wire::Accept { name, finding }).await
    }

    pub async fn decline(&self, person: PersonId) -> Result<(), Error> {
        let asking =
            self.shared.asking.lock().expect("asking").remove(&person).ok_or_else(|| Error::Stream("no request from them".into()))?;
        self.deliver_to(&asking.list, None, &Wire::Message(Message::Decline)).await
    }

    pub async fn post(&self, person: PersonId, body: &[u8]) -> Result<(), Error> {
        if body.len() > MAX_LETTER {
            return Err(Error::Publish("a letter is too long".into()));
        }
        let outbox = self.shared.change(|circle| circle.queue_letter(&person, body.to_vec(), now()));
        let outbox = outbox.ok_or_else(|| Error::Stream("not a friend".into()))?;
        if let Some(session) = self.live(&person)
            && write(&session, &Wire::Letters(outbox.clone())).await.is_ok()
        {
            return Ok(());
        }
        let records = self.records.as_ref().ok_or_else(|| Error::Publish("the friend is away and the DHT is off".into()))?;
        let pair = self.circle().friend(&person).map(|f| f.pair).ok_or_else(|| Error::Stream("not a friend".into()))?;
        let me = self.person().ok_or_else(|| Error::Stream("no person".into()))?;
        records.post(&pair, &me, &outbox).await
    }

    pub async fn collect(&self) -> Vec<(PersonId, Letter)> {
        let Some(records) = &self.records else {
            return Vec::new();
        };
        let friends: Vec<(PersonId, [u8; 32])> = self.circle().friends().map(|(p, f)| (*p, f.pair)).collect();
        let mut fresh = Vec::new();
        for (person, pair) in friends {
            let letters = records.letters(&pair, &person).await;
            if letters.is_empty() {
                continue;
            }
            let new = self.shared.change(|circle| circle.receive_letters(&person, letters));
            fresh.extend(new.into_iter().map(|letter| (person, letter)));
            if let Some(up_to) = self.circle().ack_due(&person)
                && self.deliver(&person, &Wire::LettersRead { up_to }).await.is_ok()
            {
                self.shared.change(|circle| circle.acked_by_me(&person));
            }
        }
        fresh
    }

    pub async fn publish_room(&self, room: &RecordKey) -> Result<(), Error> {
        let records = self.records.as_ref().ok_or_else(|| Error::Publish("the DHT is off".into()))?;
        records.open_room(room, &self.addr()).await
    }

    pub async fn find_room(&self, room: &RecordKey) -> Option<EndpointId> {
        let host = self.records.as_ref()?.find_room(room).await?;
        let id = host.id;
        self.learn(host);
        Some(id)
    }

    async fn locate(&self, finding: &[u8; 32], endpoint: &EndpointId) {
        if let Some(records) = &self.records
            && let Some(addr) = records.find_address(finding, endpoint).await
        {
            self.learn(addr);
        }
    }

    pub async fn remove(&self, person: PersonId) -> Result<(), Error> {
        let friend = self.shared.circle.read().expect("circle").friend(&person).cloned();
        let friend = friend.ok_or_else(|| Error::Stream("not a friend".into()))?;
        let sent = self.deliver_to(&friend.list, friend.finding.as_ref(), &Wire::Message(Message::Remove)).await;
        self.shared.change(|circle| {
            circle.remove(&person);
            circle.rotate_finding();
        });
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for person in friends {
            let _ = self.reach(&person).await;
        }
        sent
    }

    pub async fn send(&self, person: PersonId, message: &Message) -> Result<(), Error> {
        match message {
            Message::Request { .. }
            | Message::Accept { .. }
            | Message::Decline
            | Message::Remove
            | Message::Moved { .. }
            | Message::Letter { .. } => Err(Error::Stream("friendship has its own calls".into())),
            _ => self.deliver(&person, &Wire::Message(message.clone())).await,
        }
    }

    pub async fn next_message(&self) -> Option<(Peer, Message)> {
        self.messages.lock().await.recv().await
    }

    pub(crate) fn take_links(&self, links: Option<mpsc::Sender<Session>>) {
        *self.shared.linking.lock().expect("linking") = links;
    }

    pub(crate) fn has_dht(&self) -> bool {
        self.records.is_some()
    }

    pub fn own_list(&self) -> Option<DeviceList> {
        self.shared.local.read().expect("local").list.clone()
    }

    pub fn set_circle(&self, circle: Circle) {
        *self.shared.circle.write().expect("circle") = circle;
    }

    pub(crate) async fn dial(&self, to: EndpointAddr, purpose: Purpose) -> Result<Session, Error> {
        let connection = tokio::time::timeout(CONNECT_TIME, self.endpoint.connect(to, ALPN))
            .await
            .map_err(|_| Error::Handshake("no answer".into()))??;
        Session::dial(connection, &self.shared.local(), purpose).await
    }

    pub(crate) fn take_rooms(&self, rooms: Option<mpsc::Sender<Session>>) {
        *self.shared.rooms.lock().expect("rooms") = rooms;
    }

    pub(crate) async fn dial_room(&self, to: impl Into<EndpointAddr>) -> Result<Session, Error> {
        let config = QuicTransportConfig::builder()
            .keep_alive_interval(Duration::from_secs(1))
            .max_idle_timeout(Some(IdleTimeout::try_from(Duration::from_secs(15)).expect("15 s is a valid idle timeout")))
            .build();
        let options = ConnectOptions::new().with_transport_config(config);
        let connection = self.endpoint.connect_with_opts(to, ALPN, options).await?.await?;
        let session = Session::dial(connection, &self.shared.local(), Purpose::Room).await?;
        if !self.shared.whole(session.peer()) {
            return Err(Error::Handshake("not a current device of a person".into()));
        }
        Ok(session)
    }

    pub async fn close(&self) {
        self.endpoint.close().await;
    }

    fn live(&self, person: &PersonId) -> Option<Arc<Session>> {
        let friend = self.circle().friend(person).cloned()?;
        let sessions = self.shared.sessions.lock().expect("sessions");
        friend.list.devices().iter().find_map(|entry| {
            sessions
                .get(&entry.device.endpoint)
                .and_then(std::sync::Weak::upgrade)
                .filter(|s| s.connection().close_reason().is_none() && s.peer().person() == Some(*person))
        })
    }

    async fn reach(&self, person: &PersonId) -> Result<(), Error> {
        let friend = self.shared.circle.read().expect("circle").friend(person).cloned();
        let friend = friend.ok_or_else(|| Error::Stream("not a friend".into()))?;
        self.deliver_to(&friend.list, friend.finding.as_ref(), &Wire::Nothing).await
    }

    async fn deliver(&self, person: &PersonId, wire: &Wire) -> Result<(), Error> {
        let friend = self.shared.circle.read().expect("circle").friend(person).cloned();
        let friend = friend.ok_or_else(|| Error::Stream("not a friend".into()))?;
        self.deliver_to(&friend.list, friend.finding.as_ref(), wire).await
    }

    async fn deliver_to(&self, list: &DeviceList, finding: Option<&[u8; 32]>, wire: &Wire) -> Result<(), Error> {
        let bytes = wire.encode();
        let mut delivered = false;
        let mut last = Error::Stream("no devices".into());
        for entry in list.devices() {
            let endpoint = entry.device.endpoint;
            let mut session = self.link(endpoint.into(), Some(list.person())).await;
            if session.is_err()
                && let Some(finding) = finding
            {
                self.locate(finding, &endpoint).await;
                session = self.link(endpoint.into(), Some(list.person())).await;
            }
            let sent = match session {
                Ok(session) => match send(&session, bytes.as_deref()).await {
                    Err(_) => {
                        self.forget(&endpoint, &session).await;
                        match self.link(endpoint.into(), Some(list.person())).await {
                            Ok(fresh) => send(&fresh, bytes.as_deref()).await,
                            Err(error) => Err(error),
                        }
                    }
                    sent => sent,
                },
                Err(error) => Err(error),
            };
            match sent {
                Ok(()) => delivered = true,
                Err(error) => last = error,
            }
        }
        if delivered { Ok(()) } else { Err(last) }
    }

    async fn forget(&self, endpoint: &EndpointId, failed: &Arc<Session>) {
        let mut links = self.links.lock().await;
        if links.get(endpoint).is_some_and(|s| Arc::ptr_eq(s, failed)) {
            links.remove(endpoint);
        }
        drop(links);
        let mut sessions = self.shared.sessions.lock().expect("sessions");
        if sessions.get(endpoint).is_some_and(|s| std::ptr::eq(s.as_ptr(), Arc::as_ptr(failed))) {
            sessions.remove(endpoint);
        }
        drop(sessions);
        failed.close(0, b"gone quiet");
    }

    async fn cached(&self, to: &EndpointId, person: Option<PersonId>) -> Option<Arc<Session>> {
        let open = |s: &Arc<Session>| s.connection().close_reason().is_none() && person.is_none_or(|p| s.peer().person() == Some(p));
        if let Some(session) = self.links.lock().await.get(to).filter(|s| open(s)) {
            return Some(session.clone());
        }
        let live = self.shared.sessions.lock().expect("sessions").get(to).and_then(std::sync::Weak::upgrade);
        live.filter(|s| open(s) && s.peer().purpose == Purpose::Friends)
    }

    async fn link(&self, to: EndpointAddr, person: Option<PersonId>) -> Result<Arc<Session>, Error> {
        if let Some(session) = self.cached(&to.id, person).await {
            return Ok(session);
        }
        let gate = self.dialing.lock().await.entry(to.id).or_default().clone();
        let linked = {
            let _turn = tokio::time::timeout(GATE_TIME, gate.lock()).await;
            match self.cached(&to.id, person).await {
                Some(session) => Ok(session),
                None => self.dial_friend(to.clone(), person).await,
            }
        };
        let mut dialing = self.dialing.lock().await;
        if Arc::strong_count(&gate) == 2 {
            dialing.remove(&to.id);
        }
        linked
    }

    async fn dial_friend(&self, to: EndpointAddr, person: Option<PersonId>) -> Result<Arc<Session>, Error> {
        let session = self.dial(to.clone(), Purpose::Friends).await?;
        if person.is_some_and(|p| session.peer().person() != Some(p)) {
            session.close(0, b"not who was asked for");
            return Err(Error::Handshake("the device belongs to someone else".into()));
        }
        if !self.shared.current(session.peer()) {
            session.close(0, b"not a current device of a person");
            return Err(Error::Handshake("not a current device of a person".into()));
        }
        let session = Arc::new(session);
        self.links.lock().await.insert(to.id, session.clone());
        tokio::spawn(serve(session.clone(), self.sender.clone(), self.shared.clone()));
        Ok(session)
    }
}

async fn send(session: &Session, bytes: Option<&[u8]>) -> Result<(), Error> {
    let Some(bytes) = bytes else {
        return Ok(());
    };
    let mut stream = session.open_uni().await?;
    stream.send(bytes).await?;
    stream.finish().await
}

async fn write(session: &Session, wire: &Wire) -> Result<(), Error> {
    let bytes = wire.encode().ok_or_else(|| Error::Stream("not a message that travels".into()))?;
    send(session, Some(&bytes)).await
}

async fn publish(endpoint: Endpoint, records: Arc<Records>, shared: Arc<Shared>) {
    let mut changes = endpoint.watch_addr().stream();
    let mut last = None;
    loop {
        let addr = endpoint.addr();
        if !addr.addrs.is_empty() {
            let secrets: Vec<[u8; 32]> = {
                let circle = shared.circle.read().expect("circle");
                std::iter::once(*circle.finding()).chain(circle.tickets(now())).collect()
            };
            let mut published = true;
            for secret in &secrets {
                published &= records.publish_address(secret, &addr).await.is_ok();
            }
            if published {
                last = Some(addr);
            }
        }
        tokio::select! {
            changed = changes.next() => {
                if changed.is_none() {
                    return;
                }
                if changed.as_ref() == last.as_ref() {
                    continue;
                }
            }
            _ = tokio::time::sleep(jittered(REPUBLISH)) => {}
        }
    }
}

async fn accept(endpoint: Endpoint, sender: mpsc::Sender<(Peer, Message)>, shared: Arc<Shared>) {
    while let Some(incoming) = endpoint.accept().await {
        let sender = sender.clone();
        let shared = shared.clone();
        tokio::spawn(async move {
            if Source::of(&incoming.remote_addr()).is_some_and(|source| !shared.allowed(source)) {
                incoming.refuse();
                return;
            }
            let Ok(accepting) = incoming.accept() else {
                return;
            };
            let Ok(Ok(connection)) = tokio::time::timeout(STRANGER_TIME, accepting).await else {
                return;
            };
            let remote = connection.remote_id();
            if !shared.allowed(Source::Endpoint(remote)) {
                connection.close(2u32.into(), b"slow down");
                return;
            }
            let known = shared.known(&remote);
            let (pool, time) = if known { (&shared.known_handshakes, KNOWN_TIME) } else { (&shared.handshakes, STRANGER_TIME) };
            let Ok(permit) = pool.try_acquire() else {
                connection.close(2u32.into(), b"busy");
                return;
            };
            let room = shared.rooms.lock().expect("rooms").clone();
            let linking = shared.linking.lock().expect("linking").clone();
            let admit = |peer: &Peer| match peer.purpose {
                Purpose::Friends => shared.current(peer),
                Purpose::Room => room.as_ref().is_some_and(|r| !r.is_closed()) && shared.whole(peer),
                Purpose::Link => linking.as_ref().is_some_and(|l| !l.is_closed()) && shared.current(peer),
            };
            let session = Session::accept(connection, &shared.local(), time, admit).await;
            drop(permit);
            let Ok(session) = session else {
                return;
            };
            match (session.peer().purpose, room, linking) {
                (Purpose::Room, Some(room), _) => {
                    let _ = room.send(session).await;
                }
                (Purpose::Link, _, Some(linking)) => {
                    let _ = linking.send(session).await;
                }
                _ => serve(Arc::new(session), sender, shared).await,
            }
        });
    }
}

async fn serve(session: Arc<Session>, sender: mpsc::Sender<(Peer, Message)>, shared: Arc<Shared>) {
    let peer = session.peer().clone();
    {
        let mut sessions = shared.sessions.lock().expect("sessions");
        sessions.retain(|_, s| s.strong_count() > 0);
        sessions.insert(session.remote(), Arc::downgrade(&session));
    }
    if let Some(person) = peer.person() {
        let known = shared.circle.read().expect("circle").friend(&person).map(|f| f.list.version());
        if let (Some(known), Some(list)) = (known, &peer.list)
            && list.version() > known
        {
            let _ = write(&session, &Wire::ListsWanted { after: known }).await;
        }
        tell(&session, &shared, &person).await;
        let outbox = shared.circle.read().expect("circle").outbox(&person);
        if !outbox.is_empty() {
            let _ = write(&session, &Wire::Letters(outbox)).await;
        }
        acknowledge(&session, &shared, &person).await;
        let pending = shared.circle.read().expect("circle").rollovers_for(&person);
        for rollover in pending {
            if write(&session, &Wire::Rollover(Box::new(rollover))).await.is_err() {
                break;
            }
        }
    }
    while let Ok(mut stream) = session.accept_uni().await {
        let Ok(bytes) = stream.read_all(MAX_MESSAGE).await else {
            continue;
        };
        let Some(wire) = Wire::decode(&bytes) else {
            continue;
        };
        if Wire::id(&bytes).is_some_and(|id| !shared.first_time(id)) {
            continue;
        }
        let message = match wire {
            Wire::ListsWanted { after } => {
                let lists = shared.lists_after(after);
                let session = session.clone();
                tokio::spawn(async move { write(&session, &Wire::Lists(lists)).await });
                None
            }
            Wire::Lists(lists) => {
                shared.fill(&peer, lists);
                None
            }
            Wire::Letters(letters) => {
                let Some(person) = peer.person().filter(|p| shared.circle.read().expect("circle").knows(p, &peer.device)) else {
                    continue;
                };
                let fresh = shared.change(|circle| circle.receive_letters(&person, letters));
                acknowledge(&session, &shared, &person).await;
                for letter in fresh {
                    if sender.send((peer.clone(), Message::Letter { sent: letter.sent, body: letter.body })).await.is_err() {
                        return;
                    }
                }
                None
            }
            Wire::LettersRead { up_to } => {
                if let Some(person) = peer.person().filter(|p| shared.circle.read().expect("circle").knows(p, &peer.device)) {
                    shared.change(|circle| circle.acked(&person, up_to));
                }
                None
            }
            Wire::Rollover(rollover) => {
                let to = rollover.0.to();
                let moved = shared.take(&peer, Wire::Rollover(rollover));
                if shared.circle.read().expect("circle").friend(&to).is_some() {
                    let session = session.clone();
                    tokio::spawn(async move { write(&session, &Wire::Followed(to)).await });
                }
                moved
            }
            wire => shared.take(&peer, wire),
        };
        if let Some(person) = peer.person() {
            tell(&session, &shared, &person).await;
        }
        if let Some(message) = message
            && sender.send((peer.clone(), message)).await.is_err()
        {
            return;
        }
    }
}

async fn acknowledge(session: &Session, shared: &Shared, person: &PersonId) {
    let due = shared.circle.read().expect("circle").ack_due(person);
    if let Some(up_to) = due
        && write(session, &Wire::LettersRead { up_to }).await.is_ok()
    {
        shared.change(|circle| circle.acked_by_me(person));
    }
}

async fn tell(session: &Session, shared: &Shared, person: &PersonId) {
    let untold = shared.circle.read().expect("circle").untold(person);
    if untold {
        let finding = *shared.circle.read().expect("circle").finding();
        if write(session, &Wire::Finding(finding)).await.is_ok() {
            shared.change(|circle| circle.told(person));
        }
    }
}

async fn upkeep(node: std::sync::Weak<Node>) {
    loop {
        tokio::time::sleep(jittered(REPUBLISH)).await;
        let Some(node) = node.upgrade() else { return };
        let waiting = node.shared.circle.read().expect("circle").waiting_for_rollover();
        for person in waiting {
            let _ = node.reach(&person).await;
        }
        let outboxes = node.shared.circle.read().expect("circle").outboxes();
        if let (Some(records), Some(me)) = (&node.records, node.person()) {
            for (_, pair, letters) in outboxes {
                let _ = records.post(&pair, &me, &letters).await;
            }
        }
    }
}

pub(crate) fn jittered(base: Duration) -> Duration {
    let spread = base.as_millis() as u64 / 5;
    let offset = u64::from_le_bytes(crate::suite::random()) % (2 * spread + 1);
    (base + Duration::from_millis(offset)).saturating_sub(Duration::from_millis(spread))
}

fn relay_mode(relays: &Relays) -> Result<RelayMode, Error> {
    Ok(match relays {
        Relays::Public => RelayMode::Default,
        Relays::None => RelayMode::Disabled,
        Relays::Own(urls) => RelayMode::Custom(
            urls.iter().map(|url| url.parse::<RelayUrl>().map_err(|_| Error::Relay(url.clone()))).collect::<Result<RelayMap, _>>()?,
        ),
    })
}
