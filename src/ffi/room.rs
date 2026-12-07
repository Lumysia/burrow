use std::sync::Arc;

use tokio::sync::Mutex;

use super::{BurrowError, BurrowNode, endpoint};
use crate::{
    EVERYONE, Room, RoomEvent,
    session::{Receiver, Sender},
    suite::random,
};

#[derive(uniffi::Record)]
pub struct BurrowMember {
    pub slot: u16,
    pub person: String,
    pub device: String,
    pub name: String,
    pub host: bool,
    pub connected: bool,
    #[uniffi(default = None)]
    pub link: Option<BurrowPath>,
}

#[derive(uniffi::Record)]
pub struct BurrowPath {
    pub slot: u16,
    pub rtt_ms: f64,
    pub direct: bool,
    pub relay: Option<String>,
}

impl From<crate::RoomPath> for BurrowPath {
    fn from(p: crate::RoomPath) -> Self {
        Self { slot: p.slot, rtt_ms: p.rtt.as_secs_f64() * 1000.0, direct: p.relay.is_none(), relay: p.relay }
    }
}

#[derive(uniffi::Record)]
pub struct BurrowDatagram {
    pub from: u16,
    pub data: Vec<u8>,
}

#[derive(Clone, Debug, uniffi::Enum)]
pub enum BurrowRoomEvent {
    Joined { slot: u16, name: String },
    Back { slot: u16, name: String },
    Away { slot: u16, name: String },
    Left { slot: u16, name: String },
    Path { slot: u16, relayed: bool },
    Reconnecting { reason: String },
    Reconnected { seconds: f64 },
    Ended { reason: String },
    Said { slot: u16, name: String, text: String, sent: u64 },
}

impl From<RoomEvent> for BurrowRoomEvent {
    fn from(event: RoomEvent) -> Self {
        match event {
            RoomEvent::Joined { slot, name } => Self::Joined { slot, name },
            RoomEvent::Back { slot, name } => Self::Back { slot, name },
            RoomEvent::Away { slot, name } => Self::Away { slot, name },
            RoomEvent::Left { slot, name } => Self::Left { slot, name },
            RoomEvent::Path { slot, relayed } => Self::Path { slot, relayed },
            RoomEvent::Reconnecting { reason } => Self::Reconnecting { reason },
            RoomEvent::Reconnected { after } => Self::Reconnected { seconds: after.as_secs_f64() },
            RoomEvent::Ended { reason } => Self::Ended { reason },
            RoomEvent::Said { slot, name, text, sent } => Self::Said { slot, name, text, sent },
        }
    }
}

#[uniffi::export]
pub fn room_everyone() -> u16 {
    EVERYONE
}

#[uniffi::export]
pub fn new_room_secret() -> Vec<u8> {
    random::<32>().to_vec()
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn room_secret(topic: String, passphrase: String) -> Result<Vec<u8>, BurrowError> {
    Ok(super::stretched(topic, passphrase).await?.secret().to_vec())
}

pub(super) fn secret(bytes: Vec<u8>) -> Result<[u8; 32], BurrowError> {
    bytes.try_into().map_err(|_| BurrowError::Key("a room secret has 32 bytes".into()))
}

#[derive(uniffi::Object)]
pub struct BurrowStream {
    send: Mutex<Option<Sender>>,
    receive: Mutex<Receiver>,
}

impl BurrowStream {
    fn new(send: Sender, receive: Receiver) -> Arc<Self> {
        Arc::new(Self { send: Mutex::new(Some(send)), receive: Mutex::new(receive) })
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowStream {
    pub async fn send(&self, data: Vec<u8>) -> Result<(), BurrowError> {
        let mut send = self.send.lock().await;
        let send = send.as_mut().ok_or_else(|| BurrowError::Inner(crate::Error::Stream("finished".into())))?;
        Ok(send.send(&data).await?)
    }

    pub async fn finish(&self) -> Result<(), BurrowError> {
        match self.send.lock().await.take() {
            Some(send) => Ok(send.finish().await?),
            None => Ok(()),
        }
    }

    pub async fn receive(&self) -> Result<Option<Vec<u8>>, BurrowError> {
        Ok(self.receive.lock().await.recv().await?)
    }
}

#[derive(uniffi::Record)]
pub struct BurrowIncomingStream {
    pub from: u16,
    pub stream: Arc<BurrowStream>,
}

#[derive(uniffi::Object)]
pub struct BurrowRoom {
    pub(crate) room: Arc<Room>,
    runtime: tokio::runtime::Handle,
}

impl BurrowRoom {
    pub(crate) fn new(room: Arc<Room>) -> Arc<Self> {
        Arc::new(Self { room, runtime: tokio::runtime::Handle::current() })
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowRoom {
    #[uniffi::constructor]
    pub async fn host(node: Arc<BurrowNode>, name: String, secret: Vec<u8>) -> Result<Arc<Self>, BurrowError> {
        Ok(Self::new(Room::host(node.node.clone(), name, self::secret(secret)?).await?))
    }

    #[uniffi::constructor]
    pub async fn host_again(
        node: Arc<BurrowNode>,
        name: String,
        secret: Vec<u8>,
        members: Vec<BurrowMember>,
    ) -> Result<Arc<Self>, BurrowError> {
        let places = members
            .into_iter()
            .filter_map(|m| {
                Some(crate::Member {
                    slot: m.slot,
                    person: crate::PersonId::from_text(&m.person)?,
                    device: endpoint(&m.device).ok()?,
                    name: m.name,
                    host: m.host,
                    connected: false,
                })
            })
            .collect();
        Ok(Self::new(Room::host_again(node.node.clone(), name, self::secret(secret)?, places).await?))
    }

    #[uniffi::constructor]
    pub async fn join(node: Arc<BurrowNode>, host: String, name: String, secret: Vec<u8>) -> Result<Arc<Self>, BurrowError> {
        Ok(Self::new(Room::join(node.node.clone(), endpoint(&host)?, name, self::secret(secret)?).await?))
    }

    pub fn slot(&self) -> u16 {
        let _runtime = self.runtime.enter();
        self.room.slot()
    }

    pub fn members(&self) -> Vec<BurrowMember> {
        let _runtime = self.runtime.enter();
        let links = self.room.host_paths();
        self.room
            .members()
            .into_iter()
            .map(|m| BurrowMember {
                link: links.iter().find(|p| p.slot == m.slot).cloned().map(BurrowPath::from),
                slot: m.slot,
                person: m.person.to_text(),
                device: m.device.to_z32(),
                name: m.name,
                host: m.host,
                connected: m.connected,
            })
            .collect()
    }

    pub fn send_datagram(&self, to: u16, data: Vec<u8>) -> Result<(), BurrowError> {
        let _runtime = self.runtime.enter();
        Ok(self.room.send_datagram(to, &data)?)
    }

    pub async fn say(&self, text: String) -> Result<(), BurrowError> {
        Ok(self.room.say(text).await?)
    }

    pub async fn next_datagram(&self) -> Option<BurrowDatagram> {
        self.room.next_datagram().await.map(|(from, data)| BurrowDatagram { from, data })
    }

    pub async fn open_stream(&self, to: u16) -> Result<Arc<BurrowStream>, BurrowError> {
        let (send, receive) = self.room.open_stream(to).await?;
        Ok(BurrowStream::new(send, receive))
    }

    pub async fn next_stream(&self) -> Option<BurrowIncomingStream> {
        let (from, send, receive) = self.room.next_stream().await?;
        Some(BurrowIncomingStream { from, stream: BurrowStream::new(send, receive) })
    }

    pub async fn next_event(&self) -> Option<BurrowRoomEvent> {
        self.room.next_event().await.map(Into::into)
    }

    pub fn ended(&self) -> bool {
        let _runtime = self.runtime.enter();
        self.room.ended()
    }

    pub fn close(&self) {
        let _runtime = self.runtime.enter();
        self.room.close();
    }

    pub fn paths(&self) -> Vec<BurrowPath> {
        let _runtime = self.runtime.enter();
        self.room.paths().into_iter().map(BurrowPath::from).collect()
    }

    pub fn is_public(&self) -> bool {
        self.room.is_public()
    }

    pub fn places(&self) -> Option<u16> {
        self.room.places()
    }

    pub fn set_payload(&self, payload: Vec<u8>) -> Result<(), BurrowError> {
        let _runtime = self.runtime.enter();
        Ok(self.room.set_payload(payload)?)
    }

    pub fn kick(&self, slot: u16) -> Result<(), BurrowError> {
        let _runtime = self.runtime.enter();
        Ok(self.room.kick(slot)?)
    }

    pub fn ignore(&self, slot: u16, ignored: bool) -> Result<(), BurrowError> {
        let _runtime = self.runtime.enter();
        Ok(self.room.ignore(slot, ignored)?)
    }
}
