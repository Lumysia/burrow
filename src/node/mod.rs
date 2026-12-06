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

mod blobs;
mod direct;
mod links;
mod own;
mod seed;
mod shared;

pub use blobs::Progress;
pub use direct::MAX_TEXT;

use links::{accept, write};
use shared::Source;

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
    pub data: Option<std::path::PathBuf>,
    pub storage: Option<u64>,
}

impl Default for Settings {
    fn default() -> Self {
        Self { relays: Relays::Public, dht: true, bootstrap: Vec::new(), data: None, storage: None }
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

pub(super) struct Live {
    session: std::sync::Weak<Session>,
    member: bool,
}

struct Shared {
    blobs: blobs::Blobs,
    pusher: crate::push::Pusher,
    node: std::sync::OnceLock<std::sync::Weak<Node>>,
    local: RwLock<Local>,
    handshakes: tokio::sync::Semaphore,
    known_handshakes: tokio::sync::Semaphore,
    recent: std::sync::Mutex<HashMap<Source, (std::time::Instant, u32)>>,
    circle: RwLock<Circle>,
    history: RwLock<Vec<DeviceList>>,
    changes: tokio::sync::watch::Sender<u64>,
    heard: std::sync::Mutex<std::collections::VecDeque<u64>>,
    sessions: std::sync::Mutex<HashMap<EndpointId, Live>>,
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
        let blobs = blobs::Blobs::open(settings.data.as_deref(), settings.storage).await?;
        let shared = Arc::new(Shared {
            blobs,
            pusher: crate::push::Pusher::new(),
            node: std::sync::OnceLock::new(),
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
        let _ = node.shared.node.set(Arc::downgrade(&node));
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
        self.shared.close_revoked();
        self.links.lock().await.clear();
        self.shared.sessions.lock().expect("sessions").clear();
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for person in friends {
            let node = self.clone();
            tokio::spawn(async move {
                let _ = node.reach(&person).await;
            });
        }
        self.reach_own();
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
            | Message::Letter { .. }
            | Message::Direct { .. } => Err(Error::Stream("friendship has its own calls".into())),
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
        let _ = self.shared.blobs.store().shutdown().await;
    }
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

async fn upkeep(node: std::sync::Weak<Node>) {
    loop {
        tokio::time::sleep(jittered(REPUBLISH)).await;
        let Some(node) = node.upgrade() else { return };
        let waiting = node.shared.circle.read().expect("circle").waiting_for_rollover();
        for person in waiting {
            let _ = node.reach(&person).await;
        }
        node.flush_all().await;
        node.prune_seeds().await;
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
