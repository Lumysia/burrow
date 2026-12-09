use std::{
    num::NonZeroU8,
    sync::{Arc, Mutex},
    time::Duration,
};

use data_encoding::{BASE64, HEXLOWER};
use iroh::{EndpointAddr, EndpointId, RelayUrl};
use nostr::{
    nips::nip13::SingleThreadPow,
    prelude::{Event, FinalizeEvent, Keys, Kind, Tag, Timestamp, UnsignedEvent},
};
use serde::{Deserialize, Serialize};

mod slots;
mod watch;

pub use watch::{Change, Watch};

use crate::{
    Circle, Device, DeviceEntry, Error, Identity, Node, Room, Saved, Settings,
    board::Nostr,
    room::{Farewell, Public},
};

pub const MAX_PAYLOAD: usize = 1024;
pub const MIN_PLACES: u16 = 2;
pub const MAX_PLACES: u16 = 64;
pub const MAX_TOPICS: usize = 8;
const KIND: u16 = 30078;
const POW: u8 = if cfg!(test) { 8 } else { 16 };
const EXPIRY: u64 = 600;
const REFRESH: Duration = Duration::from_secs(4 * 60);
const SOONEST: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 15 });
const LOOK: Duration = Duration::from_millis(if cfg!(test) { 200 } else { 2000 });
const MAX_CONTENT: usize = 4096;
const HOME_RELAY: Duration = Duration::from_secs(60);
const PROBE_AGAIN: Duration = Duration::from_secs(15);
const SAY_GOODBYE: Duration = Duration::from_secs(10);
const CONTEXT: &[u8] = b"burrow listing v1";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Listing {
    pub id: EndpointId,
    pub places: u16,
    pub free: u16,
    pub payload: Vec<u8>,
    pub updated: u64,
    pub ticket: Ticket,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ticket {
    host: EndpointId,
    relay: Option<String>,
    secret: [u8; 32],
}

impl Ticket {
    pub fn to_bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(self).expect("encodes")
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, Error> {
        crate::strict(bytes).ok_or_else(|| Error::Refused("not a public room ticket".into()))
    }

    fn addr(&self) -> EndpointAddr {
        let relay = self.relay.as_deref().and_then(|url| url.parse::<RelayUrl>().ok());
        relay.into_iter().fold(EndpointAddr::new(self.host), |addr, url| addr.with_relay_url(url))
    }
}

#[derive(Clone, Serialize, Deserialize)]
struct Body {
    topic: [u8; 16],
    author: [u8; 32],
    host: EndpointId,
    relay: Option<String>,
    secret: [u8; 32],
    places: u16,
    free: u16,
    open: bool,
    created: u64,
    payload: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
struct Signed {
    version: u8,
    body: Body,
    signature: Vec<u8>,
}

fn signed_bytes(body: &Body) -> Vec<u8> {
    [CONTEXT, &postcard::to_stdvec(body).expect("encodes")].concat()
}

pub(crate) fn topic_tag(topic: &[u8]) -> [u8; 16] {
    let hash = blake3::derive_key("burrow lobby topic", topic);
    hash[..16].try_into().expect("16 bytes")
}

fn topic_tags(topics: &[Vec<u8>]) -> Result<Vec<[u8; 16]>, Error> {
    let mut tags: Vec<[u8; 16]> = topics.iter().map(|topic| topic_tag(topic)).collect();
    tags.sort_unstable();
    tags.dedup();
    if tags.is_empty() || tags.len() > MAX_TOPICS {
        return Err(Error::Refused(format!("a public room is listed under 1 to {MAX_TOPICS} topics")));
    }
    Ok(tags)
}

fn check(places: u16, payload: &[u8]) -> Result<(), Error> {
    if !(MIN_PLACES..=MAX_PLACES).contains(&places) {
        return Err(Error::Refused(format!("a public room has {MIN_PLACES} to {MAX_PLACES} places")));
    }
    if payload.len() > MAX_PAYLOAD {
        return Err(Error::Refused(format!("a listing's payload is at most {MAX_PAYLOAD} bytes")));
    }
    Ok(())
}

type Boards = (Option<Arc<Nostr>>, Option<slots::Boards>);

fn boards(settings: &Settings) -> Result<Boards, Error> {
    let nostr = if settings.nostr.is_empty() { None } else { Some(Arc::new(Nostr::new(&settings.nostr, settings.proxy.clone())?)) };
    let slots = slots::start(settings);
    if nostr.is_none() && slots.is_none() {
        return Err(Error::Refused("public rooms are listed on the DHT, pkarr relays or Nostr relays; turn one on".into()));
    }
    Ok((nostr, slots))
}

pub(crate) fn near(main: &Node) -> Option<String> {
    let url =
        n0_watcher::Watcher::get(&mut main.endpoint().home_relay_status()).into_iter().find(|status| status.is_connected())?.url().clone();
    let config = main.relays().get(&url)?;
    let mut text = url::Url::from(url);
    if let Some(token) = &config.auth_token {
        text.query_pairs_mut().append_pair("token", token);
    }
    Some(text.to_string())
}

async fn throwaway(settings: &Settings, near: Option<String>) -> Result<(Arc<Node>, Device), Error> {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Room".into(), added: 0 }]);
    let settings = Settings {
        relays: near.map_or_else(|| settings.relays.clone(), |url| crate::Relays::Own(vec![url])),
        proxy: settings.proxy.clone(),
        direct_too: false,
        dht: false,
        bootstrap: Vec::new(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    };
    Ok((Node::start_relayed(&device, Saved::new(Some(list), Circle::default()), &settings).await?, device))
}

async fn home_relay(node: &Node) -> Option<RelayUrl> {
    let wait = async {
        loop {
            let asked = tokio::time::Instant::now();
            while asked.elapsed() < PROBE_AGAIN {
                if let Some(url) = node.addr().relay_urls().next() {
                    return url.clone();
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            node.endpoint().network_change().await;
        }
    };
    tokio::time::timeout(HOME_RELAY, wait).await.ok()
}

struct Lister {
    nostr: Option<Arc<Nostr>>,
    slots: Option<slots::Boards>,
    keys: Keys,
    host: iroh::SecretKey,
    topics: Vec<[u8; 16]>,
    relay: String,
    secret: [u8; 32],
    places: u16,
    stamps: Stamps,
}

#[derive(Default)]
struct Stamps(Mutex<u64>);

impl Stamps {
    fn next(&self, now: u64) -> u64 {
        let mut last = self.0.lock().expect("stamps");
        *last = now.max(*last + 1);
        *last
    }
}

impl Lister {
    fn bodies(&self, free: u16, open: bool, payload: Vec<u8>) -> Vec<Body> {
        let created = self.stamps.next(crate::now());
        self.topics
            .iter()
            .map(|topic| Body {
                topic: *topic,
                author: self.keys.public_key().to_bytes(),
                host: self.host.public(),
                relay: Some(self.relay.clone()),
                secret: self.secret,
                places: self.places,
                free,
                open,
                created,
                payload: payload.clone(),
            })
            .collect()
    }

    async fn say(self: &Arc<Self>, free: u16, open: bool, payload: Vec<u8>) -> Result<(), Error> {
        let said = futures_util::future::join_all(self.bodies(free, open, payload).into_iter().map(|body| self.publish(body))).await;
        said.into_iter().collect()
    }

    fn signed(&self, body: Body) -> Signed {
        let signature = self.host.sign(&signed_bytes(&body)).to_bytes().to_vec();
        Signed { version: 1, body, signature }
    }

    async fn publish(self: &Arc<Self>, body: Body) -> Result<(), Error> {
        let (said, mut heard) = tokio::sync::mpsc::channel(2);
        if let Some(slots) = self.slots.clone() {
            let (said, body) = (said.clone(), Body { author: *body.host.as_bytes(), ..body.clone() });
            let signed = self.signed(body.clone());
            tokio::spawn(async move {
                let put = match slots::fits(&signed) {
                    Some(value) => slots::publish(&slots, &body, &value, crate::now()).await,
                    None => false,
                };
                let _ = said.send(if put { Ok(()) } else { Err(Error::Network("the DHT did not take the listing".into())) }).await;
            });
        }
        if let Some(nostr) = self.nostr.clone() {
            let (said, lister) = (said.clone(), self.clone());
            tokio::spawn(async move {
                let _ = said.send(lister.to_nostr(&nostr, body).await).await;
            });
        }
        drop(said);
        let mut last = Err(Error::Publish("no board to list on".into()));
        while let Some(result) = heard.recv().await {
            if result.is_ok() {
                return result;
            }
            last = result;
        }
        last
    }

    async fn to_nostr(&self, nostr: &Nostr, body: Body) -> Result<(), Error> {
        let content = BASE64.encode(&postcard::to_stdvec(&self.signed(body.clone())).expect("encodes"));
        let tags = vec![
            Tag::identifier(HEXLOWER.encode(&[body.host.as_bytes().as_slice(), &body.topic].concat())),
            Tag::hashtag(HEXLOWER.encode(&body.topic)),
            Tag::expiration(Timestamp::from(body.created + EXPIRY)),
        ];
        let unsigned = UnsignedEvent::new(self.keys.public_key(), Timestamp::from(body.created), Kind::Custom(KIND), tags, content);
        let difficulty = NonZeroU8::new(POW).expect("some work");
        let Ok(mined) = tokio::task::spawn_blocking(move || unsigned.mine(&SingleThreadPow, difficulty))
            .await
            .map_err(|e| Error::Publish(e.to_string()))?;
        let event = mined.finalize(&self.keys).map_err(|e| Error::Publish(e.to_string()))?;
        if nostr.publish(&event).await { Ok(()) } else { Err(Error::Network("no Nostr relay took the listing".into())) }
    }
}

fn free(room: &Room, places: u16) -> u16 {
    places.saturating_sub(u16::try_from(room.members().len()).unwrap_or(u16::MAX))
}

pub async fn host(
    settings: &Settings,
    near: Option<String>,
    topics: &[Vec<u8>],
    places: u16,
    payload: Vec<u8>,
    name: String,
) -> Result<Arc<Room>, Error> {
    check(places, &payload)?;
    let topics = topic_tags(topics)?;
    let (nostr, slots) = boards(settings)?;
    let (node, device) = throwaway(settings, near).await?;
    let Some(relay) = home_relay(&node).await else {
        node.close().await;
        return Err(Error::Network("no relay answered; a public room needs one".into()));
    };
    let secret = crate::suite::random::<32>();
    let room = match Room::host(node.clone(), name, secret).await {
        Ok(room) => room,
        Err(error) => {
            node.close().await;
            return Err(error);
        }
    };
    let lister = Arc::new(Lister {
        nostr,
        slots,
        keys: Keys::generate(),
        host: device.endpoint_secret().clone(),
        topics,
        relay: relay.to_string(),
        secret,
        places,
        stamps: Stamps::default(),
    });
    if let Err(error) = lister.say(free(&room, places), true, payload.clone()).await {
        room.close();
        return Err(error);
    }
    let mut said = (free(&room, places), payload.clone());
    let (sender, mut payloads) = tokio::sync::watch::channel(payload);
    let leaving = lister.clone();
    let farewell: Farewell = Box::pin(async move {
        let _ = tokio::time::timeout(SAY_GOODBYE, leaving.say(0, false, Vec::new())).await;
    });
    room.make_public(Public { payload: std::sync::Mutex::new(Some(sender)), farewell: std::sync::Mutex::new(Some(farewell)) }, places);
    let weak = Arc::downgrade(&room);
    tokio::spawn(async move {
        let mut last = tokio::time::Instant::now();
        loop {
            tokio::select! {
                changed = payloads.changed() => if changed.is_err() { return },
                _ = tokio::time::sleep(LOOK) => {}
            }
            let Some(room) = weak.upgrade() else { return };
            let now = (free(&room, places), payloads.borrow().clone());
            drop(room);
            if last.elapsed() >= REFRESH || (now != said && last.elapsed() >= SOONEST) {
                let _ = lister.say(now.0, true, now.1.clone()).await;
                (last, said) = (tokio::time::Instant::now(), now);
            }
        }
    });
    Ok(room)
}

pub async fn join(settings: &Settings, ticket: &Ticket, name: String) -> Result<Arc<Room>, Error> {
    let (node, _) = throwaway(settings, None).await?;
    match Room::join(node.clone(), ticket.addr(), name, ticket.secret).await {
        Ok(room) => {
            room.make_public(Public { payload: std::sync::Mutex::new(None), farewell: std::sync::Mutex::new(None) }, crate::EVERYONE);
            Ok(room)
        }
        Err(error) => {
            node.close().await;
            Err(error)
        }
    }
}

pub(crate) struct Read {
    pub(crate) listing: Listing,
    pub(crate) open: bool,
    pub(crate) author: [u8; 32],
    pub(crate) expires: u64,
}

pub(crate) fn read(event: &Event, topic: &[u8; 16], now: u64) -> Option<Read> {
    if event.kind != Kind::Custom(KIND) || event.content.len() > MAX_CONTENT || !event.id.check_pow(POW) {
        return None;
    }
    let Signed { version: 1, body, signature } = crate::strict(&BASE64.decode(event.content.as_bytes()).ok()?)? else { return None };
    if body.author != event.pubkey.to_bytes() || body.created != event.created_at.as_secs() || event.verify().is_err() {
        return None;
    }
    accept(body, &signature, topic, now)
}

fn accept(body: Body, signature: &[u8], topic: &[u8; 16], now: u64) -> Option<Read> {
    let signature = iroh::Signature::from_bytes(&signature.try_into().ok()?);
    let fits = body.topic == *topic
        && body.created <= now + 60
        && now < body.created + EXPIRY
        && (MIN_PLACES..=MAX_PLACES).contains(&body.places)
        && body.free <= body.places
        && body.payload.len() <= MAX_PAYLOAD;
    if !fits || body.host.verify(&signed_bytes(&body), &signature).is_err() {
        return None;
    }
    let ticket = Ticket { host: body.host, relay: body.relay, secret: body.secret };
    let listing = Listing { id: body.host, places: body.places, free: body.free, payload: body.payload, updated: body.created, ticket };
    Some(Read { listing, open: body.open, author: body.author, expires: body.created + EXPIRY })
}

#[cfg(test)]
mod tests;
