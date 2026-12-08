use std::sync::Arc;

use serde::{Deserialize, Serialize};

use super::{
    App, BurrowEvent,
    storage::{StorageKind, keys},
};
use crate::{Error, Member, Room, ffi::BurrowRoomEvent};

#[derive(Serialize, Deserialize)]
struct Hosted {
    name: String,
    secret: [u8; 32],
    members: Vec<Member>,
}

impl App {
    fn keep_hosted(&self, name: &str, secret: &[u8; 32], room: &Room) {
        let hosted = Hosted { name: name.to_string(), secret: *secret, members: room.members() };
        self.ground.store.later(keys::ROOM, postcard::to_stdvec(&hosted).expect("a room encodes"), StorageKind::State);
    }

    fn watch(self: &Arc<Self>, room: Arc<Room>, hosted: Option<(String, [u8; 32])>) {
        let me = Arc::downgrade(self);
        self.spawn(async move {
            while let Some(event) = room.next_event().await {
                let Some(burrow) = me.upgrade() else { return };
                if let Some((name, secret)) = &hosted
                    && !room.ended()
                {
                    burrow.keep_hosted(name, secret, &room);
                }
                burrow.emit(BurrowEvent::Room { event: BurrowRoomEvent::from(event) });
            }
        });
    }

    pub async fn host_room(self: &Arc<Self>, name: String, secret: [u8; 32]) -> Result<Arc<Room>, Error> {
        self.leave_room().await;
        let room = Room::host(self.node.clone(), name.clone(), secret).await?;
        let hosted = Hosted { name: name.clone(), secret, members: room.members() };
        self.ground.store.now(keys::ROOM, postcard::to_stdvec(&hosted).expect("a room encodes"), StorageKind::State).await?;
        self.watch(room.clone(), Some((name, secret)));
        *self.room.lock().await = Some(room.clone());
        Ok(room)
    }

    pub async fn join_room(self: &Arc<Self>, host: iroh::EndpointId, name: String, secret: [u8; 32]) -> Result<Arc<Room>, Error> {
        self.leave_room().await;
        let room = Room::join(self.node.clone(), host, name, secret).await?;
        self.watch(room.clone(), None);
        *self.room.lock().await = Some(room.clone());
        Ok(room)
    }

    pub async fn leave_room(&self) -> bool {
        let room = self.room.lock().await.take();
        let Some(room) = room else { return false };
        room.close();
        if let Err(error) = self.ground.store.delete(keys::ROOM).await {
            self.trouble(error);
        }
        true
    }

    pub async fn room(&self) -> Option<Arc<Room>> {
        self.room.lock().await.clone()
    }

    pub fn public_watch(&self, topic: &[u8]) -> Result<Arc<crate::lobby::Watch>, Error> {
        crate::lobby::Watch::start(&self.ground.config.settings, topic)
    }

    pub async fn public_host(&self, topic: &[u8], places: u16, payload: Vec<u8>, name: String) -> Result<Arc<Room>, Error> {
        crate::lobby::host(&self.ground.config.settings, crate::lobby::near(&self.node), topic, places, payload, name).await
    }

    pub async fn public_join(&self, ticket: &crate::lobby::Ticket, name: String) -> Result<Arc<Room>, Error> {
        crate::lobby::join(&self.ground.config.settings, ticket, name).await
    }

    pub(crate) async fn host_again(self: Arc<Self>) {
        let hosted = match self.ground.store.get(keys::ROOM).await {
            Ok(Some(bytes)) => crate::strict::<Hosted>(&bytes),
            Ok(None) => return,
            Err(error) => return self.trouble(error),
        };
        let Some(Hosted { name, secret, members }) = hosted else { return };
        match Room::host_again(self.node.clone(), name.clone(), secret, members).await {
            Ok(room) => {
                self.watch(room.clone(), Some((name, secret)));
                *self.room.lock().await = Some(room);
                self.emit(BurrowEvent::RoomOpenedAgain);
            }
            Err(error) => self.trouble(error),
        }
    }
}
