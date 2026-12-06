use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use data_encoding::{BASE64, HEXLOWER};
use ed25519_dalek::{Signature, Signer, VerifyingKey};
use futures_util::{SinkExt, StreamExt, future::join_all};
use n0_mainline::SigningKey;
use nostr::prelude::{
    ClientMessage, Event, EventBuilder, Filter, FinalizeEvent, Keys, Kind, RelayMessage, SecretKey, SubscriptionId, Tag, Timestamp,
};
use tokio_websockets::{ClientBuilder, Message, WebSocketStream};
use url::Url;

use super::{Board, Found, Pending};
use crate::{Error, Proxy, proxy::Stream};

pub const NOSTR_RELAYS: [&str; 4] = ["wss://nos.lol", "wss://relay.primal.net", "wss://nostr.mom", "wss://offchain.pub"];
const KIND: u16 = 30078;
const WAIT: Duration = Duration::from_secs(8);
const MAX_EVENTS: usize = 16;
const MAX_CONTENT: usize = 4096;

pub(crate) struct Nostr {
    relays: Vec<Url>,
    proxy: Option<Proxy>,
    tls: tokio_rustls::TlsConnector,
    stamped: Mutex<HashMap<String, u64>>,
}

type Socket = WebSocketStream<Box<dyn Stream>>;

impl Nostr {
    pub(crate) fn new(relays: &[String], proxy: Option<Proxy>) -> Result<Self, Error> {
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
        Ok(Self { relays, proxy, tls: Arc::new(tls).into(), stamped: Mutex::default() })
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
        let stream: Box<dyn Stream> = match &self.proxy {
            Some(proxy) => proxy.connect(host, port).await.ok()?,
            None => Box::new(tokio::net::TcpStream::connect((host, port)).await.ok()?),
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

fn tag(signer: &[u8; 32], salt: Option<&[u8]>) -> String {
    let mut hasher = blake3::Hasher::new_derive_key("burrow nostr tag");
    hasher.update(signer);
    if let Some(salt) = salt {
        hasher.update(&(salt.len() as u64).to_be_bytes());
        hasher.update(salt);
    }
    HEXLOWER.encode(hasher.finalize().as_bytes())
}

fn signed(salt: Option<&[u8]>, seq: i64, value: &[u8]) -> Vec<u8> {
    postcard::to_stdvec(&("burrow nostr record", salt, seq, value)).expect("encodes")
}

fn read(event: &Event, signer: &[u8; 32], salt: Option<&[u8]>) -> Option<Found> {
    if event.content.len() > MAX_CONTENT || event.kind != Kind::Custom(KIND) {
        return None;
    }
    let bytes = BASE64.decode(event.content.as_bytes()).ok()?;
    let (seq, value, signature): (i64, Vec<u8>, Vec<u8>) = crate::strict(&bytes)?;
    let signature = Signature::from_slice(&signature).ok()?;
    VerifyingKey::from_bytes(signer).ok()?.verify_strict(&signed(salt, seq, &value), &signature).ok()?;
    Some(Found { seq, value })
}

impl Board for Nostr {
    fn put<'a>(&'a self, signer: &'a SigningKey, salt: Option<&'a [u8]>, seq: i64, value: &'a [u8]) -> Pending<'a, Result<(), Error>> {
        Box::pin(async move {
            let author = SecretKey::from_slice(&blake3::derive_key("burrow nostr author", signer.as_bytes()))
                .map_err(|e| Error::Publish(e.to_string()))?;
            let signature = signer.sign(&signed(salt, seq, value)).to_bytes().to_vec();
            let content = BASE64.encode(&postcard::to_stdvec(&(seq, value, signature)).expect("encodes"));
            let tag = tag(signer.verifying_key().as_bytes(), salt);
            let event = EventBuilder::new(Kind::Custom(KIND), content)
                .custom_created_at(Timestamp::from(self.stamp(&tag).await))
                .tag(Tag::identifier(tag))
                .finalize(&Keys::new(author))
                .map_err(|e| Error::Publish(e.to_string()))?;
            let accepted = join_all(self.relays.iter().map(|url| self.publish_to(url, &event))).await;
            if accepted.contains(&true) { Ok(()) } else { Err(Error::Publish("no Nostr relay took the record".into())) }
        })
    }

    fn get<'a>(&'a self, signer: &'a [u8; 32], salt: Option<&'a [u8]>) -> Pending<'a, Vec<Found>> {
        Box::pin(async move {
            let filter = Filter::new().kind(Kind::Custom(KIND)).identifier(tag(signer, salt)).limit(MAX_EVENTS);
            let answers = join_all(self.relays.iter().map(|url| self.query(url, &filter))).await;
            answers.iter().flatten().filter_map(|event| read(event, signer, salt)).collect()
        })
    }
}
