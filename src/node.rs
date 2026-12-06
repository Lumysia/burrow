use std::{
    collections::HashMap,
    sync::{Arc, RwLock},
    time::Duration,
};

use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayMap, RelayMode, RelayUrl,
    endpoint::{ConnectOptions, IdleTimeout, QuicTransportConfig, presets},
};
use iroh_mainline_address_lookup::DhtAddressLookup;
use tokio::sync::{Mutex, mpsc};

use crate::{
    Device, DeviceList, Error, PersonId,
    messages::{MAX_MESSAGE, Message},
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
    shared: Arc<Shared>,
    links: Mutex<HashMap<EndpointId, Arc<Session>>>,
    messages: Mutex<mpsc::Receiver<(Peer, Message)>>,
}

struct Shared {
    local: RwLock<Local>,
    handshakes: tokio::sync::Semaphore,
    recent: std::sync::Mutex<HashMap<EndpointId, (std::time::Instant, u32)>>,
    lists: RwLock<HashMap<PersonId, DeviceList>>,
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
            return true;
        };
        let mut lists = self.lists.write().expect("lists");
        match lists.get(&list.person()) {
            Some(known) if known.version() >= list.version() => known.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device),
            _ => {
                lists.insert(list.person(), list.clone());
                true
            }
        }
    }
}

impl Node {
    pub async fn start(device: &Device, list: Option<DeviceList>, settings: &Settings) -> Result<Arc<Self>, Error> {
        let mut builder = Endpoint::builder(presets::Minimal)
            .secret_key(device.endpoint_secret().clone())
            .alpns(vec![ALPN.to_vec()])
            .relay_mode(relay_mode(&settings.relays)?);
        if settings.dht {
            builder = builder.address_lookup(DhtAddressLookup::builder());
        }
        let endpoint = builder.bind().await?;
        let (sender, messages) = mpsc::channel(64);
        let shared = Arc::new(Shared {
            local: RwLock::new(Local { device: device.clone(), list }),
            lists: RwLock::default(),
            rooms: std::sync::Mutex::new(None),
            handshakes: tokio::sync::Semaphore::new(HANDSHAKES),
            recent: std::sync::Mutex::default(),
        });
        tokio::spawn(accept(endpoint.clone(), sender, shared.clone()));
        Ok(Arc::new(Self { endpoint, shared, links: Mutex::default(), messages: Mutex::new(messages) }))
    }

    pub fn id(&self) -> EndpointId {
        self.endpoint.id()
    }

    pub fn addr(&self) -> EndpointAddr {
        self.endpoint.addr()
    }

    pub fn set_list(&self, list: DeviceList) {
        self.shared.local.write().expect("local").list = Some(list);
    }

    pub fn list(&self, person: &PersonId) -> Option<DeviceList> {
        self.shared.lists.read().expect("lists").get(person).cloned()
    }

    pub async fn send(&self, to: impl Into<EndpointAddr>, message: &Message) -> Result<Peer, Error> {
        let to = to.into();
        let session = self.link(to.clone()).await?;
        if let Err(error) = write(&session, message).await {
            self.links.lock().await.remove(&to.id);
            return Err(error);
        }
        Ok(session.peer().clone())
    }

    pub async fn next_message(&self) -> Option<(Peer, Message)> {
        self.messages.lock().await.recv().await
    }

    pub fn person(&self) -> Option<PersonId> {
        self.shared.local.read().expect("local").list.as_ref().map(DeviceList::person)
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
        Session::dial(connection, &self.shared.local(), Purpose::Room).await
    }

    pub async fn close(&self) {
        self.endpoint.close().await;
    }

    async fn link(&self, to: EndpointAddr) -> Result<Arc<Session>, Error> {
        let mut links = self.links.lock().await;
        if let Some(session) = links.get(&to.id).filter(|s| s.connection().close_reason().is_none()) {
            return Ok(session.clone());
        }
        let connection = self.endpoint.connect(to.clone(), ALPN).await?;
        let session = Session::dial(connection, &self.shared.local(), Purpose::Friends).await?;
        if session.peer().list.is_none() || !self.shared.current(session.peer()) {
            session.close(0, b"not a current device of a person");
            return Err(Error::Handshake("not a current device of a person".into()));
        }
        let session = Arc::new(session);
        links.insert(to.id, session.clone());
        Ok(session)
    }
}

async fn write(session: &Session, message: &Message) -> Result<(), Error> {
    let mut stream = session.open_uni().await?;
    stream.send(&message.encode()).await?;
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
                wanted && peer.list.is_some() && shared.current(peer)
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
                _ => read(session, sender).await,
            }
        });
    }
}

async fn read(session: Session, sender: mpsc::Sender<(Peer, Message)>) {
    while let Ok(mut stream) = session.accept_uni().await {
        let Ok(bytes) = stream.read_all(MAX_MESSAGE).await else {
            continue;
        };
        if let Some(message) = Message::decode(&bytes)
            && sender.send((session.peer().clone(), message)).await.is_err()
        {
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
