use std::sync::Arc;

use iroh::EndpointId;

use crate::session::Peer;

mod room;

use crate::{Device, DeviceEntry, DeviceList, Identity, Message, Node, PersonId, RecordKey, Records, Relays, Settings};

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum BurrowError {
    #[error("not a player's key: {0}")]
    Key(String),
    #[error(transparent)]
    Inner(#[from] crate::Error),
}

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

    #[uniffi::constructor]
    pub fn from_root(root: Vec<u8>) -> Result<Arc<Self>, BurrowError> {
        let root: [u8; 32] = root.try_into().map_err(|_| BurrowError::Key("a root has 32 bytes".into()))?;
        Ok(Arc::new(Self { identity: Identity::from_root(&root) }))
    }

    #[uniffi::constructor]
    pub fn from_recovery_phrase(phrase: String) -> Result<Arc<Self>, BurrowError> {
        let identity = Identity::from_recovery_phrase(&phrase).ok_or_else(|| BurrowError::Key("not a recovery phrase".into()))?;
        Ok(Arc::new(Self { identity }))
    }

    pub fn root(&self) -> Vec<u8> {
        self.identity.root().to_vec()
    }

    pub fn recovery_phrase(&self) -> String {
        self.identity.recovery_phrase()
    }

    pub fn id(&self) -> String {
        self.identity.id().to_text()
    }

    pub fn friend_code(&self) -> String {
        self.identity.id().friend_code()
    }

    pub fn first_list(&self, device: Arc<BurrowDevice>, label: String) -> Arc<BurrowDeviceList> {
        let entry = DeviceEntry { device: device.device.public(), label, added: crate::mailbox::now() };
        Arc::new(BurrowDeviceList { list: self.identity.list(vec![entry]) })
    }

    pub fn invite(&self, scheme: String, device: Arc<BurrowDevice>) -> String {
        crate::invite(&scheme, &self.identity.id(), &device.device.endpoint())
    }
}

#[derive(uniffi::Object)]
pub struct BurrowDeviceList {
    list: DeviceList,
}

#[derive(uniffi::Record)]
pub struct BurrowDeviceInfo {
    pub endpoint: String,
    pub label: String,
    pub added: u64,
}

#[uniffi::export]
impl BurrowDeviceList {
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

    pub fn endpoint(&self) -> String {
        self.device.endpoint().to_z32()
    }
}

#[derive(uniffi::Record)]
pub struct BurrowInvite {
    pub person: String,
    pub device: String,
}

#[uniffi::export]
pub fn read_invite(link: String) -> Option<BurrowInvite> {
    crate::read_invite(&link).map(|(person, device)| BurrowInvite { person: person.to_text(), device: device.to_z32() })
}

#[uniffi::export]
pub fn person_friend_code(id: String) -> Result<String, BurrowError> {
    Ok(PersonId::from_text(&id).ok_or_else(|| BurrowError::Key(id.clone()))?.friend_code())
}

#[uniffi::export]
pub fn hash_picture(bytes: Vec<u8>) -> Vec<u8> {
    crate::picture_hash(&bytes)
}

#[uniffi::export]
pub fn max_picture() -> u64 {
    crate::MAX_PICTURE as u64
}

#[derive(uniffi::Record)]
pub struct BurrowLetter {
    pub from: String,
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

    pub async fn open_room(&self, topic: String, passphrase: String, host: Arc<BurrowDevice>) -> Result<(), BurrowError> {
        let key = tokio::task::spawn_blocking(move || RecordKey::room(&topic, &passphrase)).await.expect("derives");
        Ok(self.records.open_room(&key, &host.device).await?)
    }

    pub async fn find_room(&self, topic: String, passphrase: String) -> Option<String> {
        let key = tokio::task::spawn_blocking(move || RecordKey::room(&topic, &passphrase)).await.expect("derives");
        self.records.find_room(&key).await.map(|id| id.to_z32())
    }

    pub async fn post(&self, from: Arc<BurrowDevice>, to: String, body: Vec<u8>) -> Result<(), BurrowError> {
        Ok(self.records.post(&from.device, endpoint(&to)?, &body).await?)
    }

    pub async fn collect(&self, me: Arc<BurrowDevice>) -> Vec<BurrowLetter> {
        let letters = self.records.collect(&me.device).await;
        letters.into_iter().map(|l| BurrowLetter { from: l.from.to_z32(), sent: l.sent, body: l.body }).collect()
    }
}

pub(crate) fn endpoint(id: &str) -> Result<EndpointId, BurrowError> {
    EndpointId::from_z32(id).map_err(|_| BurrowError::Key(id.into()))
}

#[derive(uniffi::Object)]
pub struct BurrowNode {
    pub(crate) node: Arc<Node>,
}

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
