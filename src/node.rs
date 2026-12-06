use std::{
    collections::HashMap,
    sync::{Arc, RwLock},
    time::Duration,
};

use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayMap, RelayMode, RelayUrl,
    endpoint::{ConnectOptions, Connection, IdleTimeout, QuicTransportConfig, presets},
};
use iroh_mainline_address_lookup::DhtAddressLookup;
use tokio::sync::{Mutex, mpsc};

use crate::{
    Device, DeviceList, Error, PersonId,
    messages::{MAX_MESSAGE, Message},
    session::{ALPN, Local, Peer, Purpose, Session},
};

/// Where connections go when hole punching fails.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Relays {
    /// n0's public relays: free, rate-limited, meant for development and testing.
    #[default]
    Public,
    Own(Vec<String>),
    None,
}

#[derive(Clone, Debug)]
pub struct Settings {
    pub relays: Relays,
    /// Publish this device's addresses on the Mainline DHT and find others there.
    pub dht: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self { relays: Relays::Public, dht: true }
    }
}

/// This device on the network: reachable by its key, talking to other people's devices after a handshake.
pub struct Node {
    endpoint: Endpoint,
    shared: Arc<Shared>,
    links: Mutex<HashMap<EndpointId, Arc<Session>>>,
    messages: Mutex<mpsc::Receiver<(Peer, Message)>>,
}

struct Shared {
    local: RwLock<Local>,
    /// The newest device list seen of each person. A device left out of it is refused.
    lists: RwLock<HashMap<PersonId, DeviceList>>,
    rooms: std::sync::Mutex<Option<mpsc::Sender<Connection>>>,
}

impl Shared {
    fn local(&self) -> Local {
        self.local.read().expect("local").clone()
    }

    /// Whether a peer's device is still on its person's newest list, keeping the list when it is newer.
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

/// The protocol of a room's traffic until rooms run on sessions too (relay.rs).
pub const ROOM_ALPN: &[u8] = b"burrow/room/0";

impl Node {
    /// `list`: this device's person's device list, None for a device that is not part of a person yet.
    pub async fn start(device: &Device, list: Option<DeviceList>, settings: &Settings) -> Result<Arc<Self>, Error> {
        let mut builder = Endpoint::builder(presets::Minimal)
            .secret_key(device.endpoint_secret().clone())
            .alpns(vec![ALPN.to_vec(), ROOM_ALPN.to_vec()])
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

    /// A newer device list for this device's person, shown in every handshake from now on.
    pub fn set_list(&self, list: DeviceList) {
        self.shared.local.write().expect("local").list = Some(list);
    }

    /// The newest device list seen of a person.
    pub fn list(&self, person: &PersonId) -> Option<DeviceList> {
        self.shared.lists.read().expect("lists").get(person).cloned()
    }

    /// A message to a device, by key alone (found on the DHT) or with addresses already known. The connection stays
    /// open for the next one. Gives back who it reached, as the handshake proved it.
    pub async fn send(&self, to: impl Into<EndpointAddr>, message: &Message) -> Result<Peer, Error> {
        let to = to.into();
        let session = self.link(to.clone()).await?;
        if let Err(error) = write(&session, message).await {
            self.links.lock().await.remove(&to.id);
            return Err(error);
        }
        Ok(session.peer().clone())
    }

    /// The next message from another person's device, None once the node is closed.
    pub async fn next_message(&self) -> Option<(Peer, Message)> {
        self.messages.lock().await.recv().await
    }

    /// Room connections from other devices go to `rooms` from now on (one room at a time).
    pub(crate) fn take_rooms(&self, rooms: Option<mpsc::Sender<Connection>>) {
        *self.shared.rooms.lock().expect("rooms") = rooms;
    }

    /// A connection for a room: a keep-alive every second and 15 quiet seconds before it counts as gone (relay.rs).
    pub(crate) async fn connect_room(&self, to: impl Into<EndpointAddr>) -> Result<Connection, Error> {
        let config = QuicTransportConfig::builder()
            .keep_alive_interval(Duration::from_secs(1))
            .max_idle_timeout(Some(IdleTimeout::try_from(Duration::from_secs(15)).expect("15 s is a valid idle timeout")))
            .build();
        let options = ConnectOptions::new().with_transport_config(config);
        Ok(self.endpoint.connect_with_opts(to, ROOM_ALPN, options).await?.await?)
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
            if connection.alpn() == ROOM_ALPN {
                let room = shared.rooms.lock().expect("rooms").clone();
                if let Some(room) = room {
                    let _ = room.send(connection).await;
                }
                return;
            }
            let admit = |peer: &Peer| peer.purpose == Purpose::Friends && peer.list.is_some() && shared.current(peer);
            if let Ok(session) = Session::accept(connection, &shared.local(), admit).await {
                read(session, sender).await;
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
