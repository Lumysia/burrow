use std::{
    collections::HashMap,
    sync::{Arc, RwLock},
    time::Duration,
};

use futures_lite::StreamExt;
use iroh::address_lookup::MemoryLookup;
use iroh::endpoint::PortmapperConfig;
use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayConfig, RelayMap, RelayMode, RelayUrl,
    endpoint::{ConnectOptions, IdleTimeout, IncomingAddr, QuicTransportConfig, presets},
};
use n0_watcher::Watcher;
use tokio::sync::{Mutex, mpsc};

mod blobs;
mod direct;
mod friends;
mod gossip;
mod groups;
mod keeper;
mod links;
mod moments;
mod own;
mod recovery;
mod seed;
mod shared;
mod spam;

pub use blobs::Progress;
pub use direct::MAX_TEXT;
pub use groups::GroupIn;
pub use moments::{MomentNote, NoteWhat};
pub use recovery::recovered;

use links::{accept, write};
use shared::Source;

use crate::{
    Circle, Device, DeviceEntry, DeviceList, DevicePublic, Error, Identity, Invite, Letter, MAX_LETTER, PersonId, RecordKey, Records,
    circle::Keyed,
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
pub(super) enum Install {
    Change,
    Follow(Vec<DeviceList>),
    Moved { lists: Vec<DeviceList>, from: Box<DeviceList>, statement: Box<crate::Rollover> },
    Followed { from: Box<DeviceList>, statement: Box<crate::Rollover> },
    Adopted(Vec<DeviceList>),
}

#[derive(Clone)]
pub struct Settings {
    pub relays: Relays,
    pub proxy: Option<crate::Proxy>,
    pub dht: bool,
    pub bootstrap: Vec<String>,
    pub nostr: Vec<String>,
    pub lan: bool,
    pub data: Option<std::path::PathBuf>,
    pub storage: Option<u64>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            relays: Relays::Public,
            proxy: None,
            dht: true,
            bootstrap: Vec::new(),
            nostr: crate::NOSTR_RELAYS.iter().map(|url| url.to_string()).collect(),
            lan: true,
            data: None,
            storage: None,
        }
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

const SUPERSEDED_GRACE: Duration = Duration::from_secs(5);
const REPUBLISH: Duration = Duration::from_secs(45 * 60);
const OWED_RETRY: Duration = Duration::from_secs(60);
const HISTORY: usize = 64;
const REVOKED: u32 = 3;
const SETTLE_TIME: Duration = Duration::from_secs(20);

pub struct Node {
    endpoint: Endpoint,
    _bridge: Option<crate::proxy::Bridge>,
    lan: Option<Arc<crate::lan::Heard>>,
    known: MemoryLookup,
    learned: std::sync::Mutex<HashMap<EndpointId, EndpointAddr>>,
    records: std::sync::RwLock<Option<Arc<Records>>>,
    tasks: std::sync::Mutex<Vec<tokio::task::AbortHandle>>,
    shared: Arc<Shared>,
    links: Mutex<HashMap<EndpointId, Arc<Session>>>,
    dialing: Mutex<HashMap<EndpointId, Arc<Mutex<()>>>>,
    changes: Mutex<tokio::sync::watch::Receiver<u64>>,
    messages: Mutex<mpsc::Receiver<(Peer, Message)>>,
    sender: mpsc::Sender<(Peer, Message)>,
    runtime: tokio::runtime::Handle,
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
    shared_revision: std::sync::atomic::AtomicU64,
    opened: std::sync::atomic::AtomicU64,
    settled: tokio::sync::watch::Sender<bool>,
    heard: std::sync::Mutex<std::collections::VecDeque<u64>>,
    sessions: std::sync::Mutex<HashMap<EndpointId, Live>>,
    strangers: RwLock<HashMap<PersonId, DeviceList>>,
    serving: std::sync::Mutex<Vec<(std::sync::Weak<Session>, Peer)>>,
    own_rollovers: std::sync::Mutex<Vec<(crate::Rollover, DeviceList)>>,
    surfaced: std::sync::Mutex<std::collections::HashSet<[u8; 16]>>,
    letters: std::sync::Mutex<HashMap<[u8; 16], (PersonId, EndpointId, u64)>>,
    presence: std::sync::Mutex<Option<(crate::Presence, crate::Presence)>>,
    seen: std::sync::Mutex<HashMap<EndpointId, u64>>,
    looked: std::sync::Mutex<HashMap<PersonId, std::time::Instant>>,
    linking_slot: Arc<tokio::sync::Semaphore>,
    invitations: std::sync::Mutex<HashMap<EndpointId, [u8; 32]>>,
    rooms: std::sync::Mutex<Option<mpsc::Sender<Session>>>,
    linking: std::sync::Mutex<Option<mpsc::Sender<Session>>>,
    groups: groups::Hub,
    invite_asks: std::sync::Mutex<HashMap<[u8; 32], (std::time::Instant, u32)>>,
    gossip: crate::gossip::Gossip,
}

const MAX_STRANGERS: usize = 256;
const HEARD: usize = 1024;

impl Node {
    fn keep(&self, task: impl std::future::Future<Output = ()> + Send + 'static) {
        self.tasks.lock().expect("tasks").push(tokio::spawn(task).abort_handle());
    }

    pub(crate) fn records(&self) -> Option<Arc<Records>> {
        self.records.read().expect("records").clone()
    }

    pub fn enter(&self) -> tokio::runtime::EnterGuard<'_> {
        self.runtime.enter()
    }

    pub async fn start(device: &Device, saved: crate::Saved, settings: &Settings) -> Result<Arc<Self>, Error> {
        Self::begin(device, saved, settings, false).await
    }

    pub(crate) async fn start_relayed(device: &Device, saved: crate::Saved, settings: &Settings) -> Result<Arc<Self>, Error> {
        if settings.relays == Relays::None {
            return Err(Error::Refused("a public room goes only through relays; choose relays".into()));
        }
        Self::begin(device, saved, settings, true).await
    }

    async fn begin(device: &Device, saved: crate::Saved, settings: &Settings, relayed: bool) -> Result<Arc<Self>, Error> {
        let crate::Saved { list, history, mut circle } = saved;
        circle.set_own(list.as_ref());
        let known = MemoryLookup::new();
        let (bridge, push_bridge) = match &settings.proxy {
            Some(_) if settings.relays == Relays::None => {
                return Err(Error::Refused("behind a proxy every connection goes through a relay; choose relays".into()));
            }
            Some(proxy) => (
                Some(crate::proxy::Bridge::start(proxy.clone(), None).await?),
                Some(crate::proxy::Bridge::start(proxy.clone(), Some(crate::push::public)).await?),
            ),
            None => (None, None),
        };
        let mut builder = Endpoint::builder(presets::Minimal)
            .crypto_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
            .secret_key(device.endpoint_secret().clone())
            .alpns(vec![ALPN.to_vec()])
            .relay_mode(relay_mode(&settings.relays)?)
            .address_lookup(known.clone());
        if let Some(bridge) = &bridge {
            builder = builder.clear_ip_transports().portmapper_config(PortmapperConfig::Disabled).proxy_url(bridge.url().clone());
        } else if relayed {
            builder = builder.clear_ip_transports().portmapper_config(PortmapperConfig::Disabled);
        }
        let mut boards: Vec<Box<dyn crate::board::Board>> = Vec::new();
        if settings.dht && bridge.is_none() {
            boards.push(Box::new(crate::board::Dht::start(&settings.bootstrap)?));
        }
        if !settings.nostr.is_empty() {
            boards.push(Box::new(crate::board::Nostr::new(&settings.nostr, settings.proxy.clone())?));
        }
        let records = (!boards.is_empty()).then(|| Arc::new(Records::on(boards)));
        let endpoint = builder.bind().await?;
        let (sender, messages) = mpsc::channel(64);
        let blobs = blobs::Blobs::open(settings.data.as_deref(), settings.storage).await?;
        let shared = Arc::new(Shared {
            blobs,
            pusher: crate::push::Pusher::new(push_bridge),
            node: std::sync::OnceLock::new(),
            local: RwLock::new(Local { device: device.clone(), list: list.clone(), ticket: None, tickets: Vec::new() }),
            handshakes: tokio::sync::Semaphore::new(HANDSHAKES),
            known_handshakes: tokio::sync::Semaphore::new(KNOWN_HANDSHAKES),
            recent: std::sync::Mutex::default(),
            history: RwLock::new(if history.is_empty() { list.iter().cloned().collect() } else { history }),
            changes: tokio::sync::watch::Sender::new(0),
            shared_revision: std::sync::atomic::AtomicU64::new(0),
            opened: std::sync::atomic::AtomicU64::new(0),
            settled: tokio::sync::watch::Sender::new(false),
            heard: std::sync::Mutex::default(),
            sessions: std::sync::Mutex::default(),
            circle: RwLock::new(circle),
            strangers: RwLock::default(),
            serving: std::sync::Mutex::default(),
            own_rollovers: std::sync::Mutex::default(),
            surfaced: std::sync::Mutex::default(),
            letters: std::sync::Mutex::default(),
            presence: std::sync::Mutex::default(),
            seen: std::sync::Mutex::default(),
            looked: std::sync::Mutex::default(),
            linking_slot: Arc::new(tokio::sync::Semaphore::new(1)),
            invitations: std::sync::Mutex::default(),
            rooms: std::sync::Mutex::new(None),
            linking: std::sync::Mutex::new(None),
            groups: groups::Hub::new(),
            invite_asks: std::sync::Mutex::default(),
            gossip: crate::gossip::Gossip::default(),
        });
        let mut tasks = vec![tokio::spawn(accept(endpoint.clone(), sender.clone(), shared.clone())).abort_handle()];
        if let Some(records) = &records {
            tasks.push(tokio::spawn(publish(endpoint.clone(), records.clone(), shared.clone())).abort_handle());
        }
        let changes = Mutex::new(shared.changes.subscribe());
        let node = Arc::new(Self {
            endpoint,
            lan: (settings.lan && bridge.is_none()).then(Arc::default),
            _bridge: bridge,
            known,
            learned: std::sync::Mutex::default(),
            records: std::sync::RwLock::new(records),
            tasks: std::sync::Mutex::new(tasks),
            shared,
            links: Mutex::default(),
            dialing: Mutex::default(),
            changes,
            messages: Mutex::new(messages),
            sender,
            runtime: tokio::runtime::Handle::current(),
        });
        let _ = node.shared.node.set(Arc::downgrade(&node));
        node.keep(gossip::spread(Arc::downgrade(&node)));
        if let Some(heard) = &node.lan {
            node.keep(crate::lan::announce(Arc::downgrade(&node), heard.clone()));
        }
        node.keep(upkeep(Arc::downgrade(&node)));
        node.keep(owed(Arc::downgrade(&node)));
        if !node.circle().announcements(now()).is_empty() {
            let announcing = Arc::downgrade(&node);
            node.keep(async move {
                if let Some(node) = announcing.upgrade() {
                    node.announce_recoveries().await;
                }
            });
        }
        Ok(node)
    }

    pub fn id(&self) -> EndpointId {
        self.endpoint.id()
    }

    pub fn addr(&self) -> EndpointAddr {
        self.endpoint.addr()
    }

    pub fn learn(&self, addr: EndpointAddr) {
        let before = self.learned.lock().expect("learned").insert(addr.id, addr.clone());
        self.known.add_endpoint_info(addr.clone());
        match before {
            Some(known) if known == addr => {}
            Some(known) => {
                let direct = |a: &EndpointAddr| a.ip_addrs().copied().collect::<std::collections::BTreeSet<_>>();
                let (was, now) = (direct(&known), direct(&addr));
                self.meet(addr.id, !was.is_empty() && !now.is_empty() && was.is_disjoint(&now));
            }
            None => self.meet(addr.id, false),
        }
    }

    fn meet(&self, endpoint: EndpointId, moved: bool) {
        if endpoint == self.id() {
            return;
        }
        let Some(owner) = self.shared.owner(&endpoint) else {
            if !self.connected(&endpoint) {
                self.shared.groups.reachable(endpoint);
            }
            return;
        };
        let Some(node) = self.shared.node.get().and_then(std::sync::Weak::upgrade) else { return };
        tokio::spawn(async move {
            if let Some(stale) = node.cached(&endpoint, None).await {
                if !moved {
                    return;
                }
                node.forget(&endpoint, &stale).await;
            }
            let _ = node.link(endpoint.into(), Some(owner)).await;
        });
    }

    pub(crate) fn pointers_arrived(&self) {
        for (endpoint, secret) in self.lan_candidates() {
            if let Some(addr) = self.shared.gossip.find(&crate::gossip::wanted(&secret, &endpoint), &endpoint) {
                self.learn(addr);
            }
        }
    }

    pub fn person(&self) -> Option<PersonId> {
        self.shared.local.read().expect("local").list.as_ref().map(DeviceList::person)
    }

    pub fn circle(&self) -> Circle {
        self.shared.circle.read().expect("circle").clone()
    }

    pub async fn set_list(self: &Arc<Self>, list: DeviceList) -> Result<(), Error> {
        self.keeping()?;
        if list.find(&self.id()).is_none() {
            return Err(Error::Refused(
                "this device is the keeper; hand the keeper role to another device before removing this one".into(),
            ));
        }
        self.install_list(list, Install::Change).await
    }

    pub(super) async fn install_list(self: &Arc<Self>, list: DeviceList, how: Install) -> Result<(), Error> {
        list.verify().map_err(|_| Error::Handshake("a list that does not verify".into()))?;
        {
            let mut local = self.shared.local.write().expect("local");
            let mut history = self.shared.history.write().expect("history");
            let mut circle = self.shared.circle.write().expect("circle");
            let current = local.list.clone();
            match (&how, &current) {
                (Install::Change, Some(current)) if current.person() == list.person() && list.follows_through(current, &[], now()) => {}
                (Install::Follow(between), Some(current))
                    if current.person() == list.person() && list.follows_through(current, between, now()) =>
                {
                    history.retain(|l| l.version() <= current.version());
                    history.extend(between.iter().cloned());
                }
                (Install::Moved { lists, from, .. }, Some(current)) if current == from.as_ref() && lists.last() == Some(&list) => {
                    history.clear()
                }
                (Install::Followed { from, statement }, Some(current))
                    if current == from.as_ref()
                        && statement.follows(current, now()).is_ok()
                        && list.person() == statement.to()
                        && list.key() == statement.new_key() =>
                {
                    history.clear()
                }
                (Install::Adopted(lists), None) if lists.last() == Some(&list) => *history = lists[..lists.len() - 1].to_vec(),
                (Install::Change | Install::Follow(_), _) => {
                    return Err(Error::Handshake("a list that does not follow this device's newest".into()));
                }
                _ => return Err(Error::Handshake("not a list this device may take".into())),
            }
            history.retain(|l| l.version() < list.version() || l.person() != list.person());
            history.push(list.clone());
            let extra = history.len().saturating_sub(HISTORY);
            history.drain(..extra);
            let dropped = current
                .is_some_and(|old| old.person() == list.person() && old.devices().iter().any(|e| list.find(&e.device.endpoint).is_none()));
            circle.set_own(Some(&list));
            match how {
                Install::Change if dropped => circle.rekey(),
                Install::Moved { statement, .. } => {
                    circle.fresh_keys();
                    circle.start_rollover(*statement, list.clone());
                }
                Install::Followed { statement, .. } => {
                    circle.forget_halves();
                    circle.start_rollover(*statement, list.clone());
                }
                _ => {}
            }
            local.list = Some(list);
        }
        self.shared.changed();
        let mut superseded: Vec<Arc<Session>> = self.links.lock().await.drain().map(|(_, session)| session).collect();
        superseded.extend(self.shared.sessions.lock().expect("sessions").drain().filter_map(|(_, live)| live.session.upgrade()));
        tokio::spawn(async move {
            tokio::time::sleep(SUPERSEDED_GRACE).await;
            for session in superseded {
                session.close(0, b"the device list changed");
            }
        });
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for person in friends {
            let node = self.clone();
            tokio::spawn(async move {
                let _ = node.reach(&person).await;
            });
        }
        self.reach_own();
        Ok(())
    }

    pub async fn roll_over(self: &Arc<Self>, from: &Identity, to: &Identity, devices: Vec<DeviceEntry>) -> Result<DeviceList, Error> {
        self.keeping()?;
        let old = self.own_list().ok_or_else(|| Error::Handshake("no device list".into()))?;
        if old.key() != &from.public() {
            return Err(Error::Handshake("not this person's identity".into()));
        }
        let list = to.list_kept_by(self.id(), devices);
        let statement = from.roll_over(to);
        let digest = recovery::rollover_digest(&statement, &list);
        self.move_to(statement, list.clone(), old).await?;
        self.shared.change(|circle| {
            circle.announce(from.recovery_secret(), to.id(), digest, now());
            circle.hold_recovery_key(to.id(), to.recovery_key());
        });
        self.announce_recoveries().await;
        Ok(list)
    }

    pub(crate) async fn move_to(self: &Arc<Self>, statement: crate::Rollover, list: DeviceList, from: DeviceList) -> Result<(), Error> {
        statement.follows(&from, now()).map_err(|_| Error::Handshake("not this person's rollover".into()))?;
        if list.person() != statement.to() || list.key() != statement.new_key() {
            return Err(Error::Handshake("a list of another person".into()));
        }
        self.install_list(list.clone(), Install::Moved { lists: vec![list], from: Box::new(from), statement: Box::new(statement) })
            .await
            .map_err(|_| Error::Handshake("the device list changed meanwhile; link again".into()))
    }

    pub fn history(&self) -> Vec<DeviceList> {
        self.shared.history.read().expect("history").clone()
    }

    pub(crate) async fn adopt_lists(self: &Arc<Self>, list: DeviceList, lists: Vec<DeviceList>) -> Result<(), Error> {
        self.install_list(list, Install::Adopted(lists)).await
    }

    pub fn sessions_opened(&self) -> u64 {
        self.shared.opened.load(std::sync::atomic::Ordering::Relaxed)
    }

    pub fn saved(&self) -> crate::Saved {
        let local = self.shared.local.read().expect("local");
        let history = self.shared.history.read().expect("history");
        let circle = self.shared.circle.read().expect("circle");
        crate::Saved { list: local.list.clone(), history: history.clone(), circle: circle.clone() }
    }

    pub async fn next_saved(&self) -> crate::Saved {
        let mut changes = self.changes.lock().await;
        let _ = changes.changed().await;
        changes.mark_unchanged();
        self.saved()
    }

    pub async fn publish_room(&self, room: &RecordKey) -> Result<(), Error> {
        let records = self.records().ok_or_else(|| Error::Publish("the DHT is off".into()))?;
        records.open_room(room, &self.addr()).await
    }

    pub async fn find_room(&self, room: &RecordKey) -> Option<EndpointId> {
        let host = self.records()?.find_room(room).await?;
        let id = host.id;
        self.learn(host);
        Some(id)
    }

    pub(super) async fn locate(&self, finding: &[u8; 32], endpoint: &EndpointId) -> bool {
        let keys = crate::gossip::wanted(finding, endpoint);
        let near = self.lan.as_ref().and_then(|heard| heard.find(finding, endpoint));
        if let Some(addr) = near.or_else(|| self.shared.gossip.find(&keys, endpoint)) {
            self.learn(addr);
            return true;
        }
        let boards = async {
            match &self.records() {
                Some(records) => records.find_address(finding, endpoint).await,
                None => None,
            }
        };
        let (asked, found) = tokio::join!(self.ask_friends(&keys, endpoint), boards);
        let found: Vec<EndpointAddr> = asked.into_iter().chain(found).collect();
        let any = !found.is_empty();
        for addr in found {
            self.learn(addr);
        }
        any
    }

    pub async fn send(&self, person: PersonId, message: &Message) -> Result<(), Error> {
        self.usable()?;
        match message {
            Message::Request { .. }
            | Message::Accept { .. }
            | Message::Decline
            | Message::Remove
            | Message::Moved { .. }
            | Message::Letter { .. }
            | Message::Direct { .. }
            | Message::Moment { .. } => Err(Error::Stream("friendship has its own calls".into())),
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
        self.records().is_some()
    }

    pub fn own_list(&self) -> Option<DeviceList> {
        self.shared.local.read().expect("local").list.clone()
    }

    pub fn set_circle(&self, mut circle: Circle) {
        circle.set_own(self.own_list().as_ref());
        *self.shared.circle.write().expect("circle") = circle;
    }

    pub(crate) async fn dial(&self, to: EndpointAddr, purpose: Purpose) -> Result<Session, Error> {
        let id = to.id;
        match self.dial_once(to, purpose).await {
            Ok(session) => Ok(session),
            Err(error) => match self.finding_for(&id) {
                Some(finding) if self.locate(&finding, &id).await => self.dial_once(id.into(), purpose).await,
                _ => Err(error),
            },
        }
    }

    pub(crate) fn endpoint(&self) -> &Endpoint {
        &self.endpoint
    }

    pub(crate) fn watch_changes(&self) -> tokio::sync::watch::Receiver<u64> {
        self.shared.changes.subscribe()
    }

    pub(crate) fn lan_secrets(&self) -> Vec<[u8; 32]> {
        if self.own_list().is_none() {
            return Vec::new();
        }
        let circle = self.shared.circle.read().expect("circle");
        std::iter::once(circle.finding().secret).chain(circle.tickets(now())).chain(circle.replies()).collect()
    }

    pub(crate) fn lan_candidates(&self) -> Vec<(EndpointId, [u8; 32])> {
        let own: Vec<EndpointId> =
            self.own_list().map(|list| list.devices().iter().map(|e| e.device.endpoint).collect()).unwrap_or_default();
        let mut candidates: Vec<(EndpointId, [u8; 32])> =
            self.shared.invitations.lock().expect("invitations").iter().map(|(device, ticket)| (*device, *ticket)).collect();
        let circle = self.shared.circle.read().expect("circle");
        candidates.extend(own.into_iter().filter(|e| *e != self.id()).map(|e| (e, circle.finding().secret)));
        for (_, friend) in circle.friends() {
            if let Some(finding) = friend.finding {
                candidates.extend(friend.list.devices().iter().map(|e| (e.device.endpoint, finding.secret)));
            }
        }
        candidates
    }

    fn finding_for(&self, endpoint: &EndpointId) -> Option<[u8; 32]> {
        let own = self.own_list().is_some_and(|list| list.find(endpoint).is_some());
        let circle = self.shared.circle.read().expect("circle");
        if own {
            return Some(circle.finding().secret);
        }
        let (person, friend) = circle.friends().find(|(_, f)| f.list.find(endpoint).is_some())?;
        friend.finding.map(|k| k.secret).or_else(|| circle.welcome_reply(person))
    }

    async fn dial_once(&self, to: EndpointAddr, purpose: Purpose) -> Result<Session, Error> {
        let connection = tokio::time::timeout(CONNECT_TIME, self.endpoint.connect(to, ALPN))
            .await
            .map_err(|_| Error::Handshake("no answer".into()))??;
        let local = Local {
            ticket: self.shared.invitations.lock().expect("invitations").get(&connection.remote_id()).copied(),
            ..self.shared.local()
        };
        Session::dial(connection, &local, purpose).await
    }

    #[doc(hidden)]
    pub fn finding_secret(&self) -> [u8; 32] {
        self.shared.circle.read().expect("circle").finding().secret
    }

    #[doc(hidden)]
    pub fn pair_with(&self, person: &PersonId) -> Option<[u8; 32]> {
        self.shared.circle.read().expect("circle").pair(person)
    }

    pub(crate) fn linking_slot(&self) -> Option<tokio::sync::OwnedSemaphorePermit> {
        self.shared.linking_slot.clone().try_acquire_owned().ok()
    }

    pub(crate) fn guard(&self, session: &Arc<Session>, list: Option<DeviceList>) -> bool {
        let peer = Peer { list: list.or_else(|| session.peer().list.clone()), ..session.peer().clone() };
        self.shared.serve(session, peer.clone());
        if self.shared.dropped(&peer) {
            session.close(REVOKED, b"no longer a current device of this circle");
            return false;
        }
        true
    }

    pub(crate) fn take_rooms(&self, rooms: Option<mpsc::Sender<Session>>) {
        *self.shared.rooms.lock().expect("rooms") = rooms;
    }

    pub(crate) async fn dial_room(&self, to: impl Into<EndpointAddr>, room: Option<&RecordKey>) -> Result<Session, Error> {
        let config = QuicTransportConfig::builder()
            .keep_alive_interval(Duration::from_secs(1))
            .max_idle_timeout(Some(IdleTimeout::try_from(Duration::from_secs(15)).expect("15 s is a valid idle timeout")))
            .build();
        let options = ConnectOptions::new().with_transport_config(config);
        let to: EndpointAddr = to.into();
        let id = to.id;
        let connect = |to: EndpointAddr| {
            let options = options.clone();
            async move { Ok::<_, Error>(self.endpoint.connect_with_opts(to, ALPN, options).await?.await?) }
        };
        let connection = match connect(to).await {
            Ok(connection) => connection,
            Err(error) => match self.finding_for(&id) {
                Some(finding) if self.locate(&finding, &id).await => connect(id.into()).await?,
                _ => match room {
                    Some(room) if self.find_room(room).await == Some(id) => connect(id.into()).await?,
                    _ => return Err(error),
                },
            },
        };
        Session::dial(connection, &self.shared.local(), Purpose::Room).await
    }

    pub async fn close(&self) {
        for task in std::mem::take(&mut *self.tasks.lock().expect("tasks")) {
            task.abort();
        }
        self.records.write().expect("records").take();
        self.take_rooms(None);
        self.endpoint.close().await;
        let _ = self.shared.blobs.store().shutdown().await;
        if let Some(bridge) = &self._bridge {
            bridge.stop();
        }
        self.shared.pusher.stop();
    }
}

async fn publish(endpoint: Endpoint, records: Arc<Records>, shared: Arc<Shared>) {
    let siblings = shared.local().list.is_some_and(|list| list.devices().len() > 1);
    let away = shared.circle.read().expect("circle").away_long(now());
    if siblings && away {
        let mut settled = shared.settled.subscribe();
        let _ = tokio::time::timeout(SETTLE_TIME, settled.wait_for(|done| *done)).await;
    }
    let mut addresses = endpoint.watch_addr().stream();
    let mut circle = shared.changes.subscribe();
    let mut grouped = shared.groups.subscribe();
    let mut last: Option<(EndpointAddr, Vec<[u8; 32]>, Vec<EndpointId>)> = None;
    let mut refresh = tokio::time::Instant::now() + jittered(REPUBLISH);
    loop {
        if tokio::time::Instant::now() >= refresh {
            last = None;
            refresh = tokio::time::Instant::now() + jittered(REPUBLISH);
        }
        let addr = endpoint.addr();
        let (secrets, tickets) = {
            let circle = shared.circle.read().expect("circle");
            let tickets = circle.tickets(now());
            let secrets: Vec<[u8; 32]> = std::iter::once(circle.finding().secret)
                .chain(tickets.iter().copied())
                .chain(circle.replies())
                .chain(shared.groups.addresses())
                .collect();
            (secrets, tickets)
        };
        let devices: Vec<EndpointId> =
            shared.local().list.map(|list| list.devices().iter().map(|e| e.device.endpoint).collect()).unwrap_or_default();
        let current = (addr.clone(), secrets.clone(), devices.clone());
        let joining = shared.circle.read().expect("circle").is_joining();
        if !joining && !addr.addrs.is_empty() && last.as_ref() != Some(&current) {
            let mut published = true;
            for secret in &secrets {
                published &= records.publish_address(secret, &addr).await.is_ok();
            }
            for ticket in &tickets {
                published &= records.publish_door(ticket, &devices).await.is_ok();
            }
            if published {
                last = Some(current);
            }
        }
        tokio::select! {
            changed = addresses.next() => {
                if changed.is_none() {
                    return;
                }
            }
            changed = circle.changed() => {
                if changed.is_err() {
                    return;
                }
            }
            changed = grouped.changed() => {
                if changed.is_err() {
                    return;
                }
            }
            _ = tokio::time::sleep_until(refresh) => {}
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
        node.announce_recoveries().await;
        node.prune_seeds().await;
        let outboxes = node.shared.circle.read().expect("circle").outboxes();
        if let Some(records) = &node.records() {
            for (_, pair, letters) in outboxes {
                let _ = records.post(&pair, &node.id(), &letters).await;
            }
        }
    }
}

async fn owed(node: std::sync::Weak<Node>) {
    loop {
        tokio::time::sleep(jittered(OWED_RETRY)).await;
        let Some(node) = node.upgrade() else { return };
        let owing = {
            let circle = node.shared.circle.read().expect("circle");
            !circle.farewells().is_empty() || !circle.welcomes().is_empty()
        };
        if owing {
            node.say_owed().await;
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
        Relays::Own(urls) => RelayMode::Custom(urls.iter().map(|url| relay(url)).collect::<Result<RelayMap, _>>()?),
    })
}

fn relay(text: &str) -> Result<RelayConfig, Error> {
    let mut url = url::Url::parse(text).map_err(|_| Error::Relay(text.into()))?;
    let token = url.query_pairs().find(|(name, _)| name == "token").map(|(_, value)| value.into_owned());
    url.set_query(None);
    let config = RelayConfig::from(RelayUrl::from(url));
    Ok(match token {
        Some(token) => config.with_auth_token(token),
        None => config,
    })
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod recovery_tests;
