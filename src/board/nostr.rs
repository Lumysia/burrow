use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use data_encoding::{BASE64, HEXLOWER};
use futures_util::{SinkExt, StreamExt, future::join_all};
use n0_mainline::SigningKey;
use nostr::prelude::{
    ClientMessage, Event, EventBuilder, Filter, FinalizeEvent, Keys, Kind, RelayMessage, SecretKey, SubscriptionId, Tag, Timestamp,
};
use tokio_websockets::{ClientBuilder, Message, WebSocketStream};
use url::Url;

use super::{Board, Found, Pending, Signed, Slot};
use crate::{Error, Route, proxy::Stream};

pub const NOSTR_RELAYS: [&str; 4] = ["wss://nos.lol", "wss://relay.primal.net", "wss://nostr.mom", "wss://offchain.pub"];
const KIND: u16 = 30078;
const WAIT: Duration = Duration::from_secs(8);
const REFUSED_AGAIN: Duration = Duration::from_secs(1);
const MAX_EVENTS: usize = 16;
const MAX_CONTENT: usize = 4096;

pub(crate) struct Nostr {
    relays: Vec<Url>,
    route: Route,
    tls: tokio_rustls::TlsConnector,
    stamped: Mutex<HashMap<String, u64>>,
}

type Socket = WebSocketStream<Box<dyn Stream>>;

impl Nostr {
    pub(crate) fn new(relays: &[String], route: Route) -> Result<Self, Error> {
        let relays = relays
            .iter()
            .map(|text| {
                Url::parse(text)
                    .ok()
                    .filter(|url| matches!(url.scheme(), "ws" | "wss") && url.host_str().is_some())
                    .ok_or_else(|| Error::Relay(text.clone()))
            })
            .collect::<Result<_, _>>()?;
        let roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
        let tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
            .with_safe_default_protocol_versions()
            .map_err(|e| Error::Publish(e.to_string()))?
            .with_root_certificates(roots)
            .with_no_client_auth();
        Ok(Self { relays, route, tls: Arc::new(tls).into(), stamped: Mutex::default() })
    }

    async fn stamp(&self, tag: &str) -> u64 {
        loop {
            let now = crate::now();
            let wait = {
                let mut stamped = self.stamped.lock().expect("stamped");
                stamped.retain(|_, at| now < at.saturating_add(60));
                match stamped.get(tag) {
                    Some(at) if *at >= now => Duration::from_millis(1000),
                    _ => {
                        stamped.insert(tag.to_owned(), now);
                        return now;
                    }
                }
            };
            tokio::time::sleep(wait).await;
        }
    }

    async fn open(&self, url: &Url) -> Option<Socket> {
        let host = url.host_str()?.trim_start_matches('[').trim_end_matches(']');
        let port = url.port_or_known_default()?;
        let stream: Box<dyn Stream> = loop {
            match self.route.connect(host, port).await {
                Ok(stream) => break stream,
                Err(error) => {
                    tracing::debug!(target: "burrow", relay = %url, route = %self.route, %error, "could not reach a Nostr relay");
                    if error.kind() != std::io::ErrorKind::ConnectionRefused {
                        return None;
                    }
                    tokio::time::sleep(REFUSED_AGAIN).await;
                }
            }
        };
        let stream: Box<dyn Stream> = if url.scheme() == "wss" {
            let name = rustls::pki_types::ServerName::try_from(host.to_owned()).ok()?;
            Box::new(self.tls.connect(name, stream).await.ok()?)
        } else {
            stream
        };
        let uri = url.as_str().parse().ok()?;
        let (socket, _) = ClientBuilder::from_uri(uri).connect_on(stream).await.ok()?;
        Some(socket)
    }

    pub(crate) async fn publish(&self, event: &Event) -> bool {
        join_all(self.relays.iter().map(|url| self.publish_to(url, event))).await.contains(&true)
    }

    pub(crate) fn relays(&self) -> &[Url] {
        &self.relays
    }

    pub(crate) async fn subscribe(&self, url: &Url, filter: &Filter, events: &tokio::sync::mpsc::Sender<Event>) -> bool {
        let Some(mut socket) = tokio::time::timeout(WAIT, self.open(url)).await.ok().flatten() else { return false };
        let id = SubscriptionId::new(HEXLOWER.encode(&crate::suite::random::<8>()));
        if socket.send(Message::text(ClientMessage::req(id.clone(), vec![filter.clone()]).as_json())).await.is_err() {
            return false;
        }
        while let Some(Ok(message)) = socket.next().await {
            match message.as_text().map(RelayMessage::from_json) {
                Some(Ok(RelayMessage::Event { subscription_id, event })) if *subscription_id == id => {
                    if events.send(event.into_owned()).await.is_err() {
                        break;
                    }
                }
                Some(Ok(RelayMessage::Closed { subscription_id, .. })) if *subscription_id == id => break,
                _ => {}
            }
        }
        let _ = socket.close().await;
        true
    }

    async fn publish_to(&self, url: &Url, event: &Event) -> bool {
        let attempt = async {
            let mut socket = self.open(url).await?;
            socket.send(Message::text(ClientMessage::event(event.clone()).as_json())).await.ok()?;
            while let Some(Ok(message)) = socket.next().await {
                if let Some(Ok(RelayMessage::Ok { event_id, status, .. })) = message.as_text().map(RelayMessage::from_json)
                    && event_id == event.id
                {
                    let _ = socket.close().await;
                    return Some(status);
                }
            }
            None
        };
        tokio::time::timeout(WAIT, attempt).await.ok().flatten().unwrap_or(false)
    }

    async fn query(&self, url: &Url, filter: &Filter) -> Vec<Event> {
        let attempt = async {
            let mut events = Vec::new();
            let Some(mut socket) = self.open(url).await else { return events };
            let id = SubscriptionId::new(HEXLOWER.encode(&crate::suite::random::<8>()));
            if socket.send(Message::text(ClientMessage::req(id.clone(), vec![filter.clone()]).as_json())).await.is_err() {
                return events;
            }
            while let Some(Ok(message)) = socket.next().await {
                match message.as_text().map(RelayMessage::from_json) {
                    Some(Ok(RelayMessage::Event { subscription_id, event })) if *subscription_id == id && events.len() < MAX_EVENTS => {
                        events.push(event.into_owned())
                    }
                    Some(Ok(RelayMessage::EndOfStoredEvents(ended) | RelayMessage::Closed { subscription_id: ended, .. }))
                        if *ended == id =>
                    {
                        break;
                    }
                    _ => {}
                }
            }
            let _ = socket.send(Message::text(ClientMessage::close(id).as_json())).await;
            let _ = socket.close().await;
            events
        };
        let mut found = Vec::new();
        let _ = tokio::time::timeout(WAIT, async { found = attempt.await }).await;
        found
    }
}

fn derived(context: &str, slot: &Slot, secret: bool) -> [u8; 32] {
    let mut hasher = blake3::Hasher::new_derive_key(context);
    if secret {
        hasher.update(slot.seal);
    }
    hasher.update(&slot.signer);
    if let Some(salt) = slot.salt {
        hasher.update(&(salt.len() as u64).to_be_bytes());
        hasher.update(salt);
    }
    *hasher.finalize().as_bytes()
}

fn tag(slot: &Slot) -> String {
    HEXLOWER.encode(&derived("burrow nostr tag", slot, false))
}

fn author(slot: &Slot) -> Result<Keys, Error> {
    let secret = SecretKey::from_slice(&derived("burrow nostr author", slot, true)).map_err(|e| Error::Publish(e.to_string()))?;
    Ok(Keys::new(secret))
}

fn read(event: &Event, slot: &Slot) -> Option<Found> {
    if event.content.len() > MAX_CONTENT || event.kind != Kind::Custom(KIND) {
        return None;
    }
    let signed: Signed = crate::strict(&BASE64.decode(event.content.as_bytes()).ok()?)?;
    signed.verify(&slot.signer, slot.salt).then_some(Found { seq: signed.seq, value: signed.value })
}

impl Board for Nostr {
    fn put<'a>(&'a self, slot: &'a Slot<'a>, key: &'a SigningKey, seq: i64, value: &'a [u8]) -> Pending<'a, Result<(), Error>> {
        Box::pin(async move {
            let author = author(slot)?;
            let content = BASE64.encode(&postcard::to_stdvec(&Signed::new(key, slot.salt, seq, value)).expect("encodes"));
            let tag = tag(slot);
            let event = EventBuilder::new(Kind::Custom(KIND), content)
                .custom_created_at(Timestamp::from(self.stamp(&tag).await))
                .tag(Tag::identifier(tag))
                .finalize(&author)
                .map_err(|e| Error::Publish(e.to_string()))?;
            let accepted = join_all(self.relays.iter().map(|url| self.publish_to(url, &event))).await;
            if accepted.contains(&true) { Ok(()) } else { Err(Error::Network("no Nostr relay took the record".into())) }
        })
    }

    fn probe(&self) -> Pending<'_, Vec<super::Probe>> {
        Box::pin(async move {
            join_all(self.relays.iter().map(|url| async move {
                let started = std::time::Instant::now();
                let opened = tokio::time::timeout(WAIT, self.open(url)).await.ok().flatten().is_some();
                let ms = started.elapsed().as_millis() as u64;
                let note = if opened { String::new() } else { "no websocket within 8 s".into() };
                super::Probe { target: url.to_string(), reached: opened, ms, note }
            }))
            .await
        })
    }

    fn get<'a>(&'a self, slot: &'a Slot<'a>) -> Pending<'a, Vec<Found>> {
        Box::pin(async move {
            let Ok(author) = author(slot) else { return Vec::new() };
            let filter = Filter::new().kind(Kind::Custom(KIND)).author(author.public_key()).identifier(tag(slot)).limit(MAX_EVENTS);
            let answers = join_all(self.relays.iter().map(|url| self.query(url, &filter))).await;
            answers.iter().flatten().filter(|event| event.pubkey == author.public_key()).filter_map(|event| read(event, slot)).collect()
        })
    }
}
