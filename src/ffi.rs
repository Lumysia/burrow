use std::{collections::HashMap, sync::Arc};

use iroh::EndpointId;

use crate::session::Peer;

use crate::{Device, DeviceEntry, DeviceList, Identity, Message, Node, PersonId, RecordKey, Records, Relays, Room, Settings};

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum BurrowError {
    #[error("not a player's key: {0}")]
    Key(String),
    #[error(transparent)]
    Inner(#[from] crate::Error),
}

/// A person: the identity every one of their devices holds. Keep `root()` in the Keychain, on each device.
#[derive(uniffi::Object)]
pub struct BurrowIdentity {
    identity: Identity,
}

#[uniffi::export]
impl BurrowIdentity {
    #[uniffi::constructor]
    pub fn generate() -> Arc<Self> {
        Arc::new(Self { identity: Identity::generate() })
    }

    /// The identity from its 32-byte root. A 0.1 player's secret is a root too: their 0.2 identity.
    #[uniffi::constructor]
    pub fn from_root(root: Vec<u8>) -> Result<Arc<Self>, BurrowError> {
        let root: [u8; 32] = root.try_into().map_err(|_| BurrowError::Key("a root has 32 bytes".into()))?;
        Ok(Arc::new(Self { identity: Identity::from_root(&root) }))
    }

    /// The identity 24 recovery words write out. Throws when the words are wrong or out of order.
    #[uniffi::constructor]
    pub fn from_recovery_phrase(phrase: String) -> Result<Arc<Self>, BurrowError> {
        let identity = Identity::from_recovery_phrase(&phrase).ok_or_else(|| BurrowError::Key("not a recovery phrase".into()))?;
        Ok(Arc::new(Self { identity }))
    }

    pub fn root(&self) -> Vec<u8> {
        self.identity.root().to_vec()
    }

    /// 24 words to show once, for "I already have one" on a new device.
    pub fn recovery_phrase(&self) -> String {
        self.identity.recovery_phrase()
    }

    pub fn id(&self) -> String {
        self.identity.id().to_text()
    }

    pub fn friend_code(&self) -> String {
        self.identity.id().friend_code()
    }

    /// The first device list of a new person: just this device, under `label` ("iPhone", "Mac").
    pub fn first_list(&self, device: Arc<BurrowDevice>, label: String) -> Arc<BurrowDeviceList> {
        let entry = DeviceEntry { device: device.device.public(), label, added: crate::mailbox::now() };
        Arc::new(BurrowDeviceList { list: self.identity.list(vec![entry]) })
    }

    /// The link (or QR code) for adding this person, reaching them at `device`. `scheme` is the app's own URL scheme.
    pub fn invite(&self, scheme: String, device: Arc<BurrowDevice>) -> String {
        crate::invite(&scheme, &self.identity.id(), &device.device.endpoint())
    }
}

/// A person's devices, signed by their identity. Keep `bytes()` next to the identity and start the node with it.
#[derive(uniffi::Object)]
pub struct BurrowDeviceList {
    list: DeviceList,
}

/// One device in a list.
#[derive(uniffi::Record)]
pub struct BurrowDeviceInfo {
    pub endpoint: String,
    pub label: String,
    /// When it was added, in seconds since 1970.
    pub added: u64,
}

#[uniffi::export]
impl BurrowDeviceList {
    /// Throws unless the bytes are a list its person signed.
    #[uniffi::constructor]
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Arc<Self>, BurrowError> {
        let list: DeviceList = postcard::from_bytes(&bytes).map_err(|_| BurrowError::Key("not a device list".into()))?;
        list.verify().map_err(|e| BurrowError::Key(e.to_string()))?;
        Ok(Arc::new(Self { list }))
    }

    pub fn bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(&self.list).expect("encodes")
    }

    pub fn person(&self) -> String {
        self.list.person().to_text()
    }

    /// Newer lists have larger versions.
    pub fn version(&self) -> u64 {
        self.list.version()
    }

    pub fn devices(&self) -> Vec<BurrowDeviceInfo> {
        self.list
            .devices()
            .iter()
            .map(|d| BurrowDeviceInfo { endpoint: d.device.endpoint.to_z32(), label: d.label.clone(), added: d.added })
            .collect()
    }
}

/// This device's own keys. Keep `secret()` in the Keychain without sync: it never leaves the device.
#[derive(uniffi::Object)]
pub struct BurrowDevice {
    device: Device,
}

#[uniffi::export]
impl BurrowDevice {
    #[uniffi::constructor]
    pub fn generate() -> Arc<Self> {
        Arc::new(Self { device: Device::generate() })
    }

    #[uniffi::constructor]
    pub fn from_secret(secret: Vec<u8>) -> Result<Arc<Self>, BurrowError> {
        let device = Device::from_bytes(&secret).map_err(|e| BurrowError::Key(e.to_string()))?;
        Ok(Arc::new(Self { device }))
    }

    pub fn secret(&self) -> Vec<u8> {
        self.device.to_bytes()
    }

    /// The device's address on the network.
    pub fn endpoint(&self) -> String {
        self.device.endpoint().to_z32()
    }
}

/// Who an invite link names: the person, and the device to reach them at.
#[derive(uniffi::Record)]
pub struct BurrowInvite {
    pub person: String,
    pub device: String,
}

/// The person and device an invite link names, nil for anything else.
#[uniffi::export]
pub fn read_invite(link: String) -> Option<BurrowInvite> {
    crate::read_invite(&link).map(|(person, device)| BurrowInvite { person: person.to_text(), device: device.to_z32() })
}

/// Someone's friend code from their id.
#[uniffi::export]
pub fn person_friend_code(id: String) -> Result<String, BurrowError> {
    Ok(PersonId::from_text(&id).ok_or_else(|| BurrowError::Key(id.clone()))?.friend_code())
}

/// The hash a profile names a picture by (BLAKE3). A picture whose hash is not the one asked for is not that picture.
#[uniffi::export]
pub fn hash_picture(bytes: Vec<u8>) -> Vec<u8> {
    crate::picture_hash(&bytes)
}

/// The largest picture a profile may carry, in bytes.
#[uniffi::export]
pub fn max_picture() -> u64 {
    crate::MAX_PICTURE as u64
}

#[derive(uniffi::Record)]
pub struct BurrowLetter {
    pub from: String,
    /// Seconds since 1970 as the sender signed it: keep the newest seen from each sender, drop the rest.
    pub sent: u64,
    pub body: Vec<u8>,
}

#[derive(uniffi::Object)]
pub struct BurrowRecords {
    records: Records,
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowRecords {
    #[uniffi::constructor]
    pub async fn start() -> Result<Arc<Self>, BurrowError> {
        Ok(Arc::new(Self { records: Records::start()? }))
    }

    pub async fn open_room(&self, title_id: u64, passphrase: String, host: Arc<BurrowDevice>) -> Result<(), BurrowError> {
        Ok(self.records.open_room(&RecordKey::room(title_id, &passphrase), &host.device).await?)
    }

    pub async fn find_room(&self, title_id: u64, passphrase: String) -> Option<String> {
        self.records.find_room(&RecordKey::room(title_id, &passphrase)).await.map(|id| id.to_z32())
    }

    pub async fn post(&self, from: Arc<BurrowDevice>, to: String, body: Vec<u8>) -> Result<(), BurrowError> {
        Ok(self.records.post(&from.device, endpoint(&to)?, &body).await?)
    }

    pub async fn collect(&self, me: Arc<BurrowDevice>) -> Vec<BurrowLetter> {
        let letters = self.records.collect(&me.device).await;
        letters.into_iter().map(|l| BurrowLetter { from: l.from.to_z32(), sent: l.sent, body: l.body }).collect()
    }
}

fn endpoint(id: &str) -> Result<EndpointId, BurrowError> {
    EndpointId::from_z32(id).map_err(|_| BurrowError::Key(id.into()))
}

#[derive(uniffi::Object)]
pub struct BurrowNode {
    node: Arc<Node>,
}

/// A device on the other end of a connection, and the person it belongs to.
#[derive(uniffi::Record)]
pub struct BurrowPeer {
    pub person: String,
    pub device: String,
}

impl From<&Peer> for BurrowPeer {
    fn from(peer: &Peer) -> Self {
        Self { person: peer.person().map(|p| p.to_text()).unwrap_or_default(), device: peer.device.endpoint.to_z32() }
    }
}

#[derive(uniffi::Record)]
pub struct BurrowMessage {
    pub from: BurrowPeer,
    pub message: Message,
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowNode {
    /// `relays`: where connections go when hole punching fails, n0's public relays when None, the given ones, or
    /// none at all for an empty list.
    #[uniffi::constructor]
    pub async fn start(
        device: Arc<BurrowDevice>,
        list: Arc<BurrowDeviceList>,
        relays: Option<Vec<String>>,
    ) -> Result<Arc<Self>, BurrowError> {
        let relays = match relays {
            None => Relays::Public,
            Some(urls) if urls.is_empty() => Relays::None,
            Some(urls) => Relays::Own(urls),
        };
        Ok(Arc::new(Self { node: Node::start(&device.device, Some(list.list.clone()), &Settings { relays, dht: true }).await? }))
    }

    /// Sends one message to a device, and gives back whose it is.
    pub async fn send(&self, to: String, message: Message) -> Result<BurrowPeer, BurrowError> {
        Ok(BurrowPeer::from(&self.node.send(endpoint(&to)?, &message).await?))
    }

    pub async fn next_message(&self) -> Option<BurrowMessage> {
        let (from, message) = self.node.next_message().await?;
        Some(BurrowMessage { from: BurrowPeer::from(&from), message })
    }

    pub async fn close(&self) {
        self.node.close().await;
    }
}

#[derive(uniffi::Record)]
pub struct BurrowMember {
    pub id: String,
    pub name: String,
    pub host: bool,
    /// False while their link is down and the room keeps their place.
    pub connected: bool,
}

/// A room this player hosts or joined, carrying the engine's virtual LAN (relay.rs).
#[derive(uniffi::Object)]
pub struct BurrowRoom {
    room: Arc<Room>,
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowRoom {
    /// `name`: how the others in the room see this player.
    #[uniffi::constructor]
    pub async fn host(node: Arc<BurrowNode>, name: String) -> Result<Arc<Self>, BurrowError> {
        Ok(Arc::new(Self { room: Room::host(node.node.clone(), name).await? }))
    }

    /// Joins the room `host` (a player's key, as find_room gives it) hosts, and stays across outages until it closes.
    #[uniffi::constructor]
    pub async fn join(node: Arc<BurrowNode>, host: String, name: String) -> Result<Arc<Self>, BurrowError> {
        Ok(Arc::new(Self { room: Room::join(node.node.clone(), endpoint(&host)?, name).await? }))
    }

    /// This player's address on the virtual LAN.
    pub fn address(&self) -> String {
        self.room.address().to_string()
    }

    /// DM_NETWORK, DM_VLAN_IP and DM_VLAN_RELAY for the game.
    pub fn engine_env(&self) -> HashMap<String, String> {
        self.room.engine_env().into_iter().collect()
    }

    /// Everyone in the room, this player included, the host first.
    pub fn members(&self) -> Vec<BurrowMember> {
        self.room
            .members()
            .into_iter()
            .map(|m| BurrowMember {
                id: EndpointId::from_bytes(&m.id).map(|id| id.to_z32()).unwrap_or_default(),
                name: m.name,
                host: m.host,
                connected: m.connected,
            })
            .collect()
    }

    /// The host closed the room or turned this player away.
    pub fn ended(&self) -> bool {
        self.room.ended()
    }

    pub fn close(&self) {
        self.room.close();
    }
}
