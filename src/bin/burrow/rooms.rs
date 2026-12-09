use std::{collections::BTreeMap, sync::Arc};

use burrow::{
    EVERYONE, RecordKey, Room,
    ffi::BurrowRoomEvent,
    lobby::{Change, Listing, Watch},
};
use serde_json::{Value, json};
use tokio::sync::Mutex;

use crate::{
    act::{Daemon, endpoint, text},
    inbox::{hex, room_event},
    wire::Request,
};

pub type Lobbies = Mutex<BTreeMap<String, (Arc<Watch>, Arc<std::sync::Mutex<BTreeMap<String, Listing>>>)>>;

fn room_secret(secret: &str) -> [u8; 32] {
    RecordKey::room("burrow cli room", secret).secret()
}

fn listing(listing: &Listing) -> Value {
    json!({
        "listing": listing.id.to_z32(),
        "places": listing.places,
        "free": listing.free,
        "payload": String::from_utf8_lossy(&listing.payload),
        "updated": listing.updated,
    })
}

impl Daemon {
    async fn room(&self) -> Option<Arc<Room>> {
        let public = self.public.lock().await.clone().filter(|room| !room.ended());
        match public {
            Some(room) => Some(room),
            None => self.app.room().await,
        }
    }

    async fn watch(&self, topic: &str) -> Result<Arc<std::sync::Mutex<BTreeMap<String, Listing>>>, String> {
        let mut lobbies = self.lobbies.lock().await;
        if let Some((_, seen)) = lobbies.get(topic) {
            return Ok(seen.clone());
        }
        let watch = self.app.public_watch(topic.as_bytes()).map_err(text)?;
        let seen = Arc::new(std::sync::Mutex::new(BTreeMap::new()));
        let (reading, kept) = (watch.clone(), seen.clone());
        tokio::spawn(async move {
            while let Some(change) = reading.next().await {
                let mut kept = kept.lock().expect("listings");
                match change {
                    Change::Listed(listing) => kept.insert(listing.id.to_z32(), listing),
                    Change::Gone(id) => kept.remove(&id.to_z32()),
                };
            }
        });
        lobbies.insert(topic.to_owned(), (watch, seen.clone()));
        Ok(seen)
    }

    async fn enter_public(&self, room: Arc<Room>) {
        if let Some(old) = self.public.lock().await.replace(room.clone()) {
            old.close();
        }
        let events = self.room_events.clone();
        let reading = room.clone();
        tokio::spawn(async move {
            while let Some(event) = reading.next_event().await {
                events.push(room_event(&BurrowRoomEvent::from(event)));
            }
        });
        self.listen(room).await;
    }

    pub async fn act_rooms(&self, request: Request) -> Result<Value, String> {
        let app = &self.app;
        match request {
            Request::RoomHost { name, secret } => {
                let room = app.host_room(name, room_secret(&secret)).await.map_err(text)?;
                self.listen(room).await;
                Ok(json!({ "hosting": app.network().id().to_z32() }))
            }
            Request::RoomJoin { host, name, secret } => {
                let room = app.join_room(endpoint(&host)?, name, room_secret(&secret)).await.map_err(text)?;
                let slot = room.slot();
                self.listen(room).await;
                Ok(json!({ "joined": host, "slot": slot }))
            }
            Request::RoomSay { text: words } => {
                self.room().await.ok_or("not in a room")?.say(words.clone()).await.map_err(text)?;
                Ok(json!({ "said": words }))
            }
            Request::RoomSend { to, text: words } => {
                let room = self.room().await.ok_or("not in a room")?;
                room.send_datagram(to.unwrap_or(EVERYONE), words.as_bytes()).map_err(text)?;
                Ok(json!({ "sent": words }))
            }
            Request::RoomMembers => {
                let room = self.room().await.ok_or("not in a room")?;
                let links = room.host_paths();
                let members: Vec<Value> = room
                    .members()
                    .into_iter()
                    .map(|m| {
                        let link = links.iter().find(|p| p.slot == m.slot);
                        json!({
                            "slot": m.slot,
                            "name": m.name,
                            "person": m.person.to_text(),
                            "host": m.host,
                            "connected": m.connected,
                            "link_ms": link.map(|p| p.rtt.as_millis() as u64),
                            "link_relay": link.and_then(|p| p.relay.clone()),
                        })
                    })
                    .collect();
                Ok(json!({ "you": room.slot(), "public": room.is_public(), "places": room.places(), "members": members }))
            }
            Request::RoomPaths => {
                let room = self.room().await.ok_or("not in a room")?;
                let paths: Vec<Value> = room
                    .paths()
                    .into_iter()
                    .map(|p| json!({ "slot": p.slot, "rtt_ms": p.rtt.as_millis() as u64, "direct": p.relay.is_none(), "relay": p.relay }))
                    .collect();
                Ok(json!({ "paths": paths }))
            }
            Request::RoomKick { slot } => {
                self.room().await.ok_or("not in a room")?.kick(slot).map_err(text)?;
                Ok(json!({ "kicked": slot }))
            }
            Request::RoomIgnore { slot, ignored } => {
                self.room().await.ok_or("not in a room")?.ignore(slot, ignored).map_err(text)?;
                Ok(json!({ "slot": slot, "ignored": ignored }))
            }
            Request::RoomLeave => {
                if let Some(public) = self.public.lock().await.take() {
                    public.close();
                    return Ok(json!({ "left": true, "public": true }));
                }
                if !app.leave_room().await {
                    return Err("not in a room".into());
                }
                Ok(json!({ "left": true }))
            }
            Request::LobbyList { topic } => {
                let seen = self.watch(&topic).await?;
                let listings: Vec<Value> = seen.lock().expect("listings").values().map(listing).collect();
                Ok(json!({ "topic": topic, "listings": listings }))
            }
            Request::LobbyHost { topic, places, payload, name } => {
                let topics: Vec<Vec<u8>> = topic.split(',').map(|t| t.as_bytes().to_vec()).collect();
                let room = app.public_host(&topics, places, payload.into_bytes(), name).await.map_err(text)?;
                let id = room.members().first().map(|m| m.device.to_z32()).unwrap_or_default();
                self.enter_public(room).await;
                Ok(json!({ "hosting": id, "topic": topic, "places": places }))
            }
            Request::LobbyJoin { topic, listing: id, name } => {
                let seen = self.watch(&topic).await?;
                let found = seen.lock().expect("listings").get(id.trim()).cloned();
                let found = found.ok_or("no such listing on that topic right now; `burrow lobby <folder> list <topic>` shows them")?;
                let room = app.public_join(&found.ticket, name).await.map_err(text)?;
                let slot = room.slot();
                self.enter_public(room).await;
                Ok(json!({ "joined": id, "slot": slot }))
            }
            _ => Err("not a room request".into()),
        }
    }

    pub async fn listen(&self, room: Arc<Room>) {
        let events = self.room_events.clone();
        let task = tokio::spawn(async move {
            while let Some((from, data)) = room.next_datagram().await {
                events.push(json!({ "event": "datagram", "from": from, "data": hex(&data), "text": String::from_utf8_lossy(&data) }));
            }
        });
        if let Some(old) = self.listening.lock().await.replace(task) {
            old.abort();
        }
    }
}
