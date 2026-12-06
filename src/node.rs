use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, RwLock},
    time::Duration,
};

use iroh::address_lookup::MemoryLookup;
use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayMap, RelayMode, RelayUrl,
    endpoint::{ConnectOptions, IdleTimeout, QuicTransportConfig, presets},
};
use iroh_mainline_address_lookup::DhtAddressLookup;
use tokio::sync::{Mutex, mpsc};

use crate::{
    Circle, Device, DeviceList, Error, Identity, PersonId,
    circle::Seen,
    mailbox::now,
    messages::{MAX_MESSAGE, Message, Wire},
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
}

impl Default for Settings {
    fn default() -> Self {
        Self { relays: Relays::Public, dht: true }
    }
}

const HANDSHAKES: usize = 32;
const RATE_PER_SOURCE: u32 = 30;
const RATE_WINDOW: Duration = Duration::from_secs(60);

pub struct Node {
    endpoint: Endpoint,
    known: MemoryLookup,
    shared: Arc<Shared>,
    links: Mutex<HashMap<EndpointId, Arc<Session>>>,
    messages: Mutex<mpsc::Receiver<(Peer, Message)>>,
}

struct Shared {
    local: RwLock<Local>,
    handshakes: tokio::sync::Semaphore,
    recent: std::sync::Mutex<HashMap<EndpointId, (std::time::Instant, u32)>>,
    circle: RwLock<Circle>,
    strangers: RwLock<HashMap<PersonId, DeviceList>>,
    asked: std::sync::Mutex<HashSet<PersonId>>,
    asking: std::sync::Mutex<HashMap<PersonId, (String, DeviceList)>>,
    rooms: std::sync::Mutex<Option<mpsc::Sender<Session>>>,
}

impl Shared {
    fn allowed(&self, from: EndpointId) -> bool {
        let mut recent = self.recent.lock().expect("recent");
        let now = std::time::Instant::now();
        recent.retain(|_, (since, _)| now.duration_since(*since) < RATE_WINDOW);
        let (_, count) = recent.entry(from).or_insert((now, 0));
        *count += 1;
        *count <= RATE_PER_SOURCE
    }

    fn local(&self) -> Local {
        self.local.read().expect("local").clone()
    }

    fn current(&self, peer: &Peer) -> bool {
        let Some(list) = &peer.list else {
            return false;
        };
        match self.circle.write().expect("circle").see(list, &peer.device, now()) {
            Seen::Current | Seen::Updated => return true,
            Seen::Stale => return false,
            Seen::Stranger => {}
        }
        let mut strangers = self.strangers.write().expect("strangers");
        match strangers.get(&list.person()) {
            Some(known) if known == list => true,
            Some(known) if !list.supersedes(known, now()) => known.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device),
            _ => {
                strangers.insert(list.person(), list.clone());
                true
            }
        }
    }

    fn friend(&self, person: &PersonId) -> bool {
        self.circle.read().expect("circle").friend(person).is_some()
    }

    fn take(&self, peer: &Peer, wire: Wire) -> Option<Message> {
        let person = peer.person()?;
        let list = peer.list.clone()?;
        match wire {
            Wire::Message(Message::Request { name }) => {
                self.asking.lock().expect("asking").insert(person, (name.clone(), list));
                Some(Message::Request { name })
            }
            Wire::Message(Message::Accept { name }) => {
                self.asked.lock().expect("asked").remove(&person).then_some(())?;
                self.circle.write().expect("circle").add(name.clone(), list);
                Some(Message::Accept { name })
            }
            Wire::Message(Message::Decline) => self.asked.lock().expect("asked").remove(&person).then_some(Message::Decline),
            Wire::Message(Message::Remove) => self.circle.write().expect("circle").remove(&person).then_some(Message::Remove),
            Wire::Message(Message::Moved { .. }) => None,
            Wire::Message(message) => self.friend(&person).then_some(message),
            Wire::Rollover(rollover) => {
                let (statement, list) = *rollover;
                let moved = self.circle.write().expect("circle").roll_over(&statement, &list, now()).ok()?;
                Some(Message::Moved { person: moved.to_text() })
            }
        }
    }
}

impl Node {
    pub async fn start(device: &Device, list: Option<DeviceList>, circle: Circle, settings: &Settings) -> Result<Arc<Self>, Error> {
        let known = MemoryLookup::new();
        let mut builder = Endpoint::builder(presets::Minimal)
            .secret_key(device.endpoint_secret().clone())
            .alpns(vec![ALPN.to_vec()])
            .relay_mode(relay_mode(&settings.relays)?)
            .address_lookup(known.clone());
        if settings.dht {
            builder = builder.address_lookup(DhtAddressLookup::builder());
        }
        let endpoint = builder.bind().await?;
        let (sender, messages) = mpsc::channel(64);
        let shared = Arc::new(Shared {
            local: RwLock::new(Local { device: device.clone(), list }),
            handshakes: tokio::sync::Semaphore::new(HANDSHAKES),
            recent: std::sync::Mutex::default(),
            circle: RwLock::new(circle),
            strangers: RwLock::default(),
            asked: std::sync::Mutex::default(),
            asking: std::sync::Mutex::default(),
            rooms: std::sync::Mutex::new(None),
        });
        tokio::spawn(accept(endpoint.clone(), sender, shared.clone()));
        Ok(Arc::new(Self { endpoint, known, shared, links: Mutex::default(), messages: Mutex::new(messages) }))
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
        self.shared.local.write().expect("local").list = Some(list);
        self.links.lock().await.clear();
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for person in friends {
            let node = self.clone();
            tokio::spawn(async move {
                let _ = node.reach(&person).await;
            });
        }
    }

    pub async fn roll_over(self: &Arc<Self>, from: &Identity, to: &Identity) -> Result<DeviceList, Error> {
        let old = self.shared.local.read().expect("local").list.clone().ok_or_else(|| Error::Handshake("no device list".into()))?;
        if old.key() != &from.public() {
            return Err(Error::Handshake("not this person's identity".into()));
        }
        let list = to.list(old.devices().to_vec());
        let wire = Wire::Rollover(Box::new((from.roll_over(to), list.clone())));
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for person in friends {
            let _ = self.deliver(&person, &wire).await;
        }
        self.set_list(list.clone()).await;
        Ok(list)
    }

    pub async fn request(&self, to: impl Into<EndpointAddr>, person: PersonId, name: String) -> Result<(), Error> {
        let session = self.link(to.into(), Some(person)).await?;
        self.shared.asked.lock().expect("asked").insert(person);
        write(&session, &Wire::Message(Message::Request { name })).await
    }

    pub async fn accept(&self, person: PersonId, name: String) -> Result<(), Error> {
        let (their_name, list) =
            self.shared.asking.lock().expect("asking").remove(&person).ok_or_else(|| Error::Stream("no request from them".into()))?;
        self.shared.circle.write().expect("circle").add(their_name, list);
        self.deliver(&person, &Wire::Message(Message::Accept { name })).await
    }

    pub async fn decline(&self, person: PersonId) -> Result<(), Error> {
        let (_, list) =
            self.shared.asking.lock().expect("asking").remove(&person).ok_or_else(|| Error::Stream("no request from them".into()))?;
        self.deliver_to(&list, &Wire::Message(Message::Decline)).await
    }

    pub async fn remove(&self, person: PersonId) -> Result<(), Error> {
        let friend = self.shared.circle.read().expect("circle").friend(&person).cloned();
        let friend = friend.ok_or_else(|| Error::Stream("not a friend".into()))?;
        let sent = self.deliver_to(&friend.list, &Wire::Message(Message::Remove)).await;
        self.shared.circle.write().expect("circle").remove(&person);
        sent
    }

    pub async fn send(&self, person: PersonId, message: &Message) -> Result<(), Error> {
        match message {
            Message::Request { .. } | Message::Accept { .. } | Message::Decline | Message::Remove | Message::Moved { .. } => {
                Err(Error::Stream("friendship has its own calls".into()))
            }
            _ => self.deliver(&person, &Wire::Message(message.clone())).await,
        }
    }

    pub async fn next_message(&self) -> Option<(Peer, Message)> {
        self.messages.lock().await.recv().await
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
        if !self.shared.current(session.peer()) {
            return Err(Error::Handshake("not a current device of a person".into()));
        }
        Ok(session)
    }

    pub async fn close(&self) {
        self.endpoint.close().await;
    }

    async fn reach(&self, person: &PersonId) -> Result<(), Error> {
        let friend = self.shared.circle.read().expect("circle").friend(person).cloned();
        let friend = friend.ok_or_else(|| Error::Stream("not a friend".into()))?;
        let mut last = Error::Stream("no devices".into());
        for entry in friend.list.devices() {
            match self.link(entry.device.endpoint.into(), Some(*person)).await {
                Ok(_) => return Ok(()),
                Err(error) => last = error,
            }
        }
        Err(last)
    }

    async fn deliver(&self, person: &PersonId, wire: &Wire) -> Result<(), Error> {
        let friend = self.shared.circle.read().expect("circle").friend(person).cloned();
        let friend = friend.ok_or_else(|| Error::Stream("not a friend".into()))?;
        self.deliver_to(&friend.list, wire).await
    }

    async fn deliver_to(&self, list: &DeviceList, wire: &Wire) -> Result<(), Error> {
        let mut delivered = false;
        let mut last = Error::Stream("no devices".into());
        for entry in list.devices() {
            let to: EndpointAddr = entry.device.endpoint.into();
            let sent = match self.link(to, Some(list.person())).await {
                Ok(session) => write(&session, wire).await,
                Err(error) => Err(error),
            };
            match sent {
                Ok(()) => delivered = true,
                Err(error) => {
                    self.links.lock().await.remove(&entry.device.endpoint);
                    last = error;
                }
            }
        }
        if delivered { Ok(()) } else { Err(last) }
    }

    async fn link(&self, to: EndpointAddr, person: Option<PersonId>) -> Result<Arc<Session>, Error> {
        let mut links = self.links.lock().await;
        if let Some(session) = links.get(&to.id).filter(|s| s.connection().close_reason().is_none())
            && person.is_none_or(|p| session.peer().person() == Some(p))
        {
            return Ok(session.clone());
        }
        let connection = self.endpoint.connect(to.clone(), ALPN).await?;
        let session = Session::dial(connection, &self.shared.local(), Purpose::Friends).await?;
        if person.is_some_and(|p| session.peer().person() != Some(p)) {
            session.close(0, b"not who was asked for");
            return Err(Error::Handshake("the device belongs to someone else".into()));
        }
        if !self.shared.current(session.peer()) {
            session.close(0, b"not a current device of a person");
            return Err(Error::Handshake("not a current device of a person".into()));
        }
        let session = Arc::new(session);
        links.insert(to.id, session.clone());
        Ok(session)
    }
}

async fn write(session: &Session, wire: &Wire) -> Result<(), Error> {
    let bytes = wire.encode().ok_or_else(|| Error::Stream("not a message that travels".into()))?;
    let mut stream = session.open_uni().await?;
    stream.send(&bytes).await?;
    stream.finish().await
}

async fn accept(endpoint: Endpoint, sender: mpsc::Sender<(Peer, Message)>, shared: Arc<Shared>) {
    while let Some(incoming) = endpoint.accept().await {
        let sender = sender.clone();
        let shared = shared.clone();
        tokio::spawn(async move {
            let Ok(accepting) = incoming.accept() else {
                return;
            };
            let Ok(connection) = accepting.await else {
                return;
            };
            if !shared.allowed(connection.remote_id()) {
                connection.close(2u32.into(), b"slow down");
                return;
            }
            let Ok(permit) = shared.handshakes.try_acquire() else {
                connection.close(2u32.into(), b"busy");
                return;
            };
            let room = shared.rooms.lock().expect("rooms").clone();
            let admit = |peer: &Peer| {
                let wanted = match peer.purpose {
                    Purpose::Friends => true,
                    Purpose::Room => room.is_some(),
                    Purpose::Link => false,
                };
                wanted && shared.current(peer)
            };
            let session = Session::accept(connection, &shared.local(), admit).await;
            drop(permit);
            let Ok(session) = session else {
                return;
            };
            match (session.peer().purpose, room) {
                (Purpose::Room, Some(room)) => {
                    let _ = room.send(session).await;
                }
                _ => read(session, sender, shared).await,
            }
        });
    }
}

async fn read(session: Session, sender: mpsc::Sender<(Peer, Message)>, shared: Arc<Shared>) {
    while let Ok(mut stream) = session.accept_uni().await {
        let Ok(bytes) = stream.read_all(MAX_MESSAGE).await else {
            continue;
        };
        let Some(message) = Wire::decode(&bytes).and_then(|wire| shared.take(session.peer(), wire)) else {
            continue;
        };
        if sender.send((session.peer().clone(), message)).await.is_err() {
            return;
        }
    }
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
