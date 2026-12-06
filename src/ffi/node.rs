use std::sync::Arc;

use super::{BurrowDevice, BurrowDeviceList, BurrowError, BurrowIdentity, endpoint};
use crate::{Circle, Message, Node, PersonId, Relays, Settings, session::Peer};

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

#[derive(uniffi::Record)]
pub struct BurrowFriend {
    pub person: String,
    pub name: String,
    pub devices: Vec<String>,
}

fn person(id: &str) -> Result<PersonId, BurrowError> {
    PersonId::from_text(id).ok_or_else(|| BurrowError::Key(id.into()))
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowNode {
    #[uniffi::constructor]
    pub async fn start(
        device: Arc<BurrowDevice>,
        list: Arc<BurrowDeviceList>,
        circle: Option<Vec<u8>>,
        relays: Option<Vec<String>>,
    ) -> Result<Arc<Self>, BurrowError> {
        let relays = match relays {
            None => Relays::Public,
            Some(urls) if urls.is_empty() => Relays::None,
            Some(urls) => Relays::Own(urls),
        };
        let circle = match circle {
            Some(bytes) => Circle::from_bytes(&bytes).map_err(|e| BurrowError::Key(e.to_string()))?,
            None => Circle::default(),
        };
        let node = Node::start(&device.device, Some(list.list.clone()), circle, &Settings { relays, dht: true }).await?;
        Ok(Arc::new(Self { node }))
    }

    pub fn circle(&self) -> Vec<u8> {
        self.node.circle().to_bytes()
    }

    pub fn friends(&self) -> Vec<BurrowFriend> {
        self.node
            .circle()
            .friends()
            .map(|(person, friend)| BurrowFriend {
                person: person.to_text(),
                name: friend.name.clone(),
                devices: friend.list.devices().iter().map(|d| d.device.endpoint.to_z32()).collect(),
            })
            .collect()
    }

    pub async fn set_list(&self, list: Arc<BurrowDeviceList>) {
        self.node.set_list(list.list.clone()).await;
    }

    pub async fn roll_over(&self, from: Arc<BurrowIdentity>, to: Arc<BurrowIdentity>) -> Result<Arc<BurrowDeviceList>, BurrowError> {
        let list = self.node.roll_over(&from.identity, &to.identity).await?;
        Ok(Arc::new(BurrowDeviceList { list }))
    }

    pub async fn request(&self, person: String, device: String, name: String) -> Result<(), BurrowError> {
        Ok(self.node.request(endpoint(&device)?, self::person(&person)?, name).await?)
    }

    pub async fn accept(&self, person: String, name: String) -> Result<(), BurrowError> {
        Ok(self.node.accept(self::person(&person)?, name).await?)
    }

    pub async fn decline(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.node.decline(self::person(&person)?).await?)
    }

    pub async fn remove(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.node.remove(self::person(&person)?).await?)
    }

    pub async fn send(&self, person: String, message: Message) -> Result<(), BurrowError> {
        Ok(self.node.send(self::person(&person)?, &message).await?)
    }

    pub async fn next_message(&self) -> Option<BurrowMessage> {
        let (from, message) = self.node.next_message().await?;
        Some(BurrowMessage { from: BurrowPeer::from(&from), message })
    }

    pub async fn close(&self) {
        self.node.close().await;
    }
}
