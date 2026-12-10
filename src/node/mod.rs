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

mod background;
mod blobs;
mod carry;
mod code;
mod diagnose;
pub(crate) use diagnose::client as web_client;
mod dialing;
mod direct;
mod fetch;
mod friends;
mod gossip;
mod groups;
mod home;
mod keep;
mod keeper;
mod links;
mod lists;
mod mail;
mod mailbox;
mod moments;
mod network;
mod notes;
mod own;
mod receive;
mod recovery;
mod room_ask;
mod seed;
mod seen;
pub(crate) use room_ask::room_ask;
mod sent;
mod serve;
mod settings;
mod shared;
mod spam;

pub(crate) use background::jittered;
use background::{owed, publish, upkeep};
pub use blobs::Progress;
pub use code::FoundByCode;
pub use diagnose::Diagnosis;
pub use direct::MAX_TEXT;
pub use groups::GroupIn;
pub use moments::{MomentNote, NoteWhat};
pub use network::{default_boards, default_pkarr_relays, default_relays};
pub use recovery::recovered;
pub(crate) use settings::{Install, relay_mode};
pub use settings::{Relays, Settings};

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

const HANDSHAKES: usize = 32;
const KNOWN_HANDSHAKES: usize = 16;
const STRANGER_TIME: Duration = Duration::from_secs(5);
const KNOWN_TIME: Duration = Duration::from_secs(15);
const RATE_PER_SOURCE: u32 = 30;
const RATE_WINDOW: Duration = Duration::from_secs(60);
const CONNECT_TIME: Duration = Duration::from_secs(10);
const GATE_TIME: Duration = Duration::from_secs(2);

const STILL_THERE: Duration = Duration::from_secs(16);
const SUPERSEDED_GRACE: Duration = Duration::from_secs(5);
/// While a remote is reachable only through a relay, iroh tries a direct path again after this,
/// doubling up to its regular minute.
const RELAYED_UPGRADE: Duration = Duration::from_secs(5);
const REPUBLISH: Duration = Duration::from_secs(45 * 60);
const OWED_RETRY: Duration = Duration::from_secs(60);
const HISTORY: usize = 64;
const REVOKED: u32 = 3;
const SETTLE_TIME: Duration = Duration::from_secs(20);
pub const LETTER_AFTER: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 30 });

pub struct Node {
    settings: std::sync::RwLock<Settings>,
    mailbox_host: Mutex<Option<crate::mailbox::Host>>,
    mail: mail::MailPath,
    deposited: std::sync::Mutex<std::collections::HashSet<([u8; 16], String)>>,
    endpoint: Endpoint,
    relay_map: RelayMap,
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
    offered_rooms: std::sync::Mutex<HashMap<[u8; 32], Option<EndpointId>>>,
    room_answers: tokio::sync::broadcast::Sender<([u8; 32], EndpointAddr)>,
    compat: std::sync::Mutex<HashMap<EndpointId, crate::session::Compat>>,
    looked: std::sync::Mutex<HashMap<PersonId, std::time::Instant>>,
    linking_slot: Arc<tokio::sync::Semaphore>,
    invitations: std::sync::Mutex<HashMap<EndpointId, [u8; 32]>>,
    rooms: std::sync::Mutex<Option<mpsc::Sender<Session>>>,
    linking: std::sync::Mutex<Option<mpsc::Sender<Session>>>,
    groups: groups::Hub,
    invite_asks: std::sync::Mutex<HashMap<[u8; 32], (std::time::Instant, u32)>>,
    gossip: crate::gossip::Gossip,
    keep: Arc<tokio::sync::Notify>,
    met: tokio::sync::broadcast::Sender<EndpointId>,
    home: std::sync::Mutex<home::Home>,
    reboard: tokio::sync::Notify,
    carried: std::sync::Mutex<carry::Carried>,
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
        let route = &settings.proxy;
        if settings.relays == Relays::None && !settings.direct_too && route.proxy().is_some() {
            return Err(Error::Refused("behind a proxy every connection goes through a relay; choose relays".into()));
        }
        let (bridge, push_bridge) = if route.used() && settings.relays != Relays::None {
            (
                Some(crate::proxy::Bridge::start(route.clone(), None).await?),
                Some(crate::proxy::Bridge::start(route.clone(), Some(crate::push::public)).await?),
            )
        } else {
            (None, None)
        };
        tracing::info!(target: "burrow", proxy = %route, direct = bridge.is_none() || settings.direct_too, "network route");
        let mode = relay_mode(&settings.relays)?;
        let relay_map: RelayMap = mode.relay_map().relays::<Vec<Arc<RelayConfig>>>().into_iter().collect();
        let mut builder = Endpoint::builder(presets::Minimal)
            .crypto_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
            .secret_key(device.endpoint_secret().clone())
            .alpns(vec![ALPN.to_vec()])
            .relay_mode(mode)
            .relayed_upgrade_interval(RELAYED_UPGRADE)
            .address_lookup(known.clone());
        let direct = bridge.is_none() || settings.direct_too;
        if let Some(bridge) = &bridge {
            builder = builder.proxy_url(bridge.url().clone());
        }
        if !direct || relayed {
            builder = builder.clear_ip_transports().portmapper_config(PortmapperConfig::Disabled);
        }
        let records = boards(settings, direct)?;
        let endpoint = builder.bind().await?;
        let (sender, messages) = mpsc::channel(64);
        let blobs = blobs::Blobs::open(settings.data.as_deref(), settings.storage).await?;
        let shared = Arc::new(Shared {
            blobs,
            pusher: crate::push::Pusher::new(push_bridge),
            node: std::sync::OnceLock::new(),
            local: RwLock::new(Local {
                device: device.clone(),
                list: list.clone(),
                ticket: None,
                tickets: Vec::new(),
                capabilities: crate::session::capabilities(),
            }),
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
            offered_rooms: std::sync::Mutex::default(),
            room_answers: tokio::sync::broadcast::channel(16).0,
            compat: std::sync::Mutex::default(),
            looked: std::sync::Mutex::default(),
            linking_slot: Arc::new(tokio::sync::Semaphore::new(1)),
            invitations: std::sync::Mutex::default(),
            rooms: std::sync::Mutex::new(None),
            linking: std::sync::Mutex::new(None),
            groups: groups::Hub::new(),
            invite_asks: std::sync::Mutex::default(),
            gossip: crate::gossip::Gossip::default(),
            keep: Arc::default(),
            met: tokio::sync::broadcast::channel(64).0,
            home: std::sync::Mutex::default(),
            reboard: tokio::sync::Notify::new(),
            carried: std::sync::Mutex::default(),
        });
        let tasks = vec![
            tokio::spawn(accept(endpoint.clone(), sender.clone(), shared.clone())).abort_handle(),
            tokio::spawn(publish(endpoint.clone(), shared.clone())).abort_handle(),
        ];
        let changes = Mutex::new(shared.changes.subscribe());
        let node = Arc::new(Self {
            mailbox_host: Mutex::default(),
            mail: mail::MailPath::default(),
            deposited: std::sync::Mutex::default(),
            settings: std::sync::RwLock::new(Settings { direct_too: direct, ..settings.clone() }),
            relay_map,
            endpoint,
            lan: (settings.lan && direct).then(Arc::default),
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
        let hosting = Arc::downgrade(&node);
        node.keep(async move {
            if let Some(node) = hosting.upgrade() {
                node.resume_hosting().await;
            }
        });
        node.rotate_receive_key().await;
        node.keep(owed(Arc::downgrade(&node)));
        node.keep(home::choose_home(Arc::downgrade(&node)));
        node.keep(keep::keep_friends(Arc::downgrade(&node), node.shared.keep.clone()));
        if settings.proxy.follows() {
            node.keep(network::follow_proxy(Arc::downgrade(&node)));
        }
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
                if !moved || tokio::time::timeout(STILL_THERE, stale.connection().closed()).await.is_err() {
                    return;
                }
                tracing::debug!(target: "burrow", remote = %endpoint, "the device moved and its old session ended");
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
        let boards = async {
            match self.records() {
                Some(records) => records.find_room(room).await,
                None => None,
            }
        };
        let friends = self.ask_for_room(room_ask(&room.secret()));
        tokio::pin!(boards, friends);
        let host = tokio::select! {
            Some(host) = &mut boards => host,
            Some(host) = &mut friends => host,
            else => return None,
        };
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

    pub(crate) async fn send_device(&self, person: PersonId, device: EndpointId, message: &Message) -> Result<(), Error> {
        let session = self.link(device.into(), Some(person)).await?;
        write(&session, &Wire::Message(message.clone())).await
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

    pub(crate) fn relays(&self) -> &RelayMap {
        &self.relay_map
    }

    pub(crate) fn endpoint(&self) -> &Endpoint {
        &self.endpoint
    }

    pub(crate) fn watch_changes(&self) -> tokio::sync::watch::Receiver<u64> {
        self.shared.changes.subscribe()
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

    pub(crate) fn take_rooms(&self, rooms: Option<mpsc::Sender<Session>>) {
        *self.shared.rooms.lock().expect("rooms") = rooms;
    }

    pub async fn close(&self) {
        for task in std::mem::take(&mut *self.tasks.lock().expect("tasks")) {
            task.abort();
        }
        self.records.write().expect("records").take();
        self.take_rooms(None);
        self.stop_mail();
        self.stop_hosting().await;
        self.endpoint.close().await;
        let _ = self.shared.blobs.store().shutdown().await;
        if let Some(bridge) = &self._bridge {
            bridge.stop();
        }
        self.shared.pusher.stop();
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod keep_tests;

#[cfg(test)]
mod home_tests;

#[cfg(test)]
mod recovery_tests;

fn boards(settings: &Settings, direct: bool) -> Result<Option<Arc<Records>>, Error> {
    let mut boards: Vec<Box<dyn crate::board::Board>> = Vec::new();
    if settings.dht && direct {
        boards.push(Box::new(crate::board::Dht::start(&settings.bootstrap)?));
    }
    if !settings.nostr.is_empty() {
        boards.push(Box::new(crate::board::Nostr::new(&settings.nostr, settings.proxy.clone())?));
    }
    if !settings.pkarr.is_empty() {
        boards.push(Box::new(crate::board::Pkarr::new(&settings.pkarr, settings.proxy.clone())?));
    }
    Ok((!boards.is_empty()).then(|| Arc::new(Records::on(boards))))
}
