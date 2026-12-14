use std::{
    num::NonZeroU8,
    sync::{Arc, LazyLock},
    time::{Duration, Instant},
};

use data_encoding::{Encoding, HEXLOWER, Specification};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use futures_util::{SinkExt, StreamExt, future::join_all};
use n0_future::time::timeout;
use nostr::prelude::{
    ClientMessage, Event, EventBuilder, FinalizeEvent, FinalizeUnsignedEvent, Filter, Keys, Kind, RelayMessage, SingleLetterTag,
    SingleThreadPow, SubscriptionId, Tag, Timestamp,
};
use simple_dns::{CLASS, Name, Packet, ResourceRecord, rdata::RData};
use tokio_websockets::{ClientBuilder, Message};
use url::Url;

use crate::{
    ShimError,
    proxy::{self, Proxy, Stream},
};

const WAIT: Duration = Duration::from_secs(8);
const MAX_PACKET: usize = 1000;
const SIGNATURE: usize = 64;
const STAMP: usize = 8;
const TTL: u32 = 300;
const NULL_TYPE: u16 = 10;
const MAX_EVENTS: usize = 64;
const MAX_CONTENT: usize = 8192;

static Z32: LazyLock<Encoding> = LazyLock::new(|| {
    let mut spec = Specification::new();
    spec.symbols.push_str("ybndrfg8ejkmcpqxot1uwisza345h769");
    spec.encoding().expect("z-base-32")
});

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct Found {
    pub seq: i64,
    pub value: Vec<u8>,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct Probe {
    pub target: String,
    pub reached: bool,
    pub millis: u64,
}

#[uniffi::export]
pub fn ed25519_public_key(seed: Vec<u8>) -> Result<Vec<u8>, ShimError> {
    Ok(signing_key(&seed)?.verifying_key().to_bytes().to_vec())
}

#[uniffi::export]
pub fn nostr_public_key(secret: Vec<u8>) -> Result<Vec<u8>, ShimError> {
    Ok(nostr_keys(&secret)?.public_key().to_bytes().to_vec())
}

fn signing_key(seed: &[u8]) -> Result<SigningKey, ShimError> {
    let seed: [u8; 32] = seed.try_into().map_err(|_| ShimError::invalid("a signing seed is 32 bytes"))?;
    Ok(SigningKey::from_bytes(&seed))
}

fn verifying_key(public: &[u8]) -> Result<[u8; 32], ShimError> {
    public.try_into().map_err(|_| ShimError::invalid("a public key is 32 bytes"))
}

fn nostr_keys(secret: &[u8]) -> Result<Keys, ShimError> {
    Ok(Keys::new(nostr::prelude::SecretKey::from_slice(secret).map_err(ShimError::invalid)?))
}

struct Server {
    text: String,
    url: Url,
}

fn servers(texts: &[String], schemes: &[&str]) -> Result<Vec<Server>, ShimError> {
    texts
        .iter()
        .map(|text| {
            Url::parse(text)
                .ok()
                .filter(|url| schemes.contains(&url.scheme()) && url.host_str().is_some())
                .map(|url| Server { text: text.clone(), url })
                .ok_or_else(|| ShimError::invalid(format!("not a server address: {text}")))
        })
        .collect()
}

pub(crate) fn web_tls() -> rustls::ClientConfig {
    let roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
    rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
        .with_safe_default_protocol_versions()
        .expect("TLS 1.2 and 1.3 are supported")
        .with_root_certificates(roots)
        .with_no_client_auth()
}

#[derive(uniffi::Object)]
pub struct Dht {
    inner: n0_mainline::Dht,
}

#[uniffi::export(async_runtime = "tokio")]
impl Dht {
    #[uniffi::constructor]
    pub async fn start(bootstrap: Vec<String>) -> Result<Arc<Self>, ShimError> {
        let inner = if bootstrap.is_empty() {
            n0_mainline::Dht::client()
        } else {
            n0_mainline::Dht::builder().bootstrap(&bootstrap).build()
        }
        .map_err(ShimError::failed)?;
        Ok(Arc::new(Self { inner }))
    }

    pub async fn put(&self, seed: Vec<u8>, salt: Option<Vec<u8>>, seq: i64, value: Vec<u8>) -> Result<(), ShimError> {
        let key = n0_mainline::SigningKey::from_bytes(&signing_key(&seed)?.to_bytes());
        let item = n0_mainline::MutableItem::new(&key, &value, seq, salt.as_deref());
        self.inner.put_mutable(item, None).await.map(|_| ()).map_err(ShimError::unreachable)
    }

    pub async fn get(&self, public: Vec<u8>, salt: Option<Vec<u8>>) -> Vec<Found> {
        let Ok(public) = verifying_key(&public) else { return Vec::new() };
        let Ok(mut items) = self.inner.get_mutable(&public, salt.as_deref(), None).await else { return Vec::new() };
        let mut found = Vec::new();
        while let Some(item) = items.next().await {
            found.push(Found { seq: item.seq(), value: item.value().to_vec() });
        }
        found
    }

    pub async fn probe(&self) -> Probe {
        let started = Instant::now();
        let nodes = self.inner.info().await.map(|info| info.routing_table_size()).unwrap_or(0);
        Probe { target: format!("mainline dht ({nodes} nodes)"), reached: nodes > 0, millis: started.elapsed().as_millis() as u64 }
    }
}

#[derive(uniffi::Object)]
pub struct Pkarr {
    relays: Vec<Server>,
    client: reqwest::Client,
}

#[uniffi::export(async_runtime = "tokio")]
impl Pkarr {
    #[uniffi::constructor]
    pub fn new(relays: Vec<String>, proxy: Option<String>) -> Result<Arc<Self>, ShimError> {
        let mut builder = reqwest::Client::builder().tls_backend_preconfigured(web_tls()).timeout(WAIT);
        if let Some(proxy) = proxy {
            builder = builder.proxy(reqwest::Proxy::all(proxy).map_err(ShimError::invalid)?);
        }
        let client = builder.build().map_err(ShimError::failed)?;
        Ok(Arc::new(Self { relays: servers(&relays, &["http", "https"])?, client }))
    }

    pub async fn put(&self, seed: Vec<u8>, seq: i64, value: Vec<u8>) -> Result<u32, ShimError> {
        let key = signing_key(&seed)?;
        let body = signed_packet(&key, seq, &value).ok_or(ShimError::TooLarge { limit: MAX_PACKET as u64 })?;
        let public = key.verifying_key().to_bytes();
        let sent = join_all(self.relays.iter().filter_map(|relay| address(&relay.url, &public)).map(|url| {
            let request = self.client.put(url).body(body.clone()).send();
            async move { request.await.is_ok_and(|response| response.status().is_success()) }
        }))
        .await;
        let accepted = sent.iter().filter(|sent| **sent).count() as u32;
        if accepted > 0 { Ok(accepted) } else { Err(ShimError::unreachable("no pkarr relay took the record")) }
    }

    pub async fn get(&self, public: Vec<u8>) -> Vec<Found> {
        let Ok(public) = verifying_key(&public) else { return Vec::new() };
        let Ok(key) = VerifyingKey::from_bytes(&public) else { return Vec::new() };
        join_all(self.relays.iter().filter_map(|relay| address(&relay.url, &public)).map(|url| async {
            let response = self.client.get(url).send().await.ok().filter(|response| response.status().is_success())?;
            read_packet(&key, &response.bytes().await.ok()?)
        }))
        .await
        .into_iter()
        .flatten()
        .collect()
    }

    pub async fn probe(&self) -> Vec<Probe> {
        join_all(self.relays.iter().map(|relay| async move {
            let started = Instant::now();
            let answered = match address(&relay.url, &[0; 32]) {
                Some(url) => self.client.get(url).send().await.is_ok(),
                None => false,
            };
            Probe { target: relay.text.clone(), reached: answered, millis: started.elapsed().as_millis() as u64 }
        }))
        .await
    }
}

fn address(relay: &Url, key: &[u8; 32]) -> Option<Url> {
    let mut url = relay.clone();
    url.path_segments_mut().ok()?.pop_if_empty().push(&Z32.encode(key));
    Some(url)
}

fn signable(seq: i64, packet: &[u8]) -> Vec<u8> {
    let mut bytes = format!("3:seqi{seq}e1:v{}:", packet.len()).into_bytes();
    bytes.extend_from_slice(packet);
    bytes
}

fn signed_packet(key: &SigningKey, seq: i64, value: &[u8]) -> Option<Vec<u8>> {
    let mut packet = Packet::new_reply(0);
    let data = RData::NULL(NULL_TYPE, simple_dns::rdata::NULL::new(value).ok()?);
    packet.answers.push(ResourceRecord::new(Name::new_unchecked(""), CLASS::IN, TTL, data));
    let packet = packet.build_bytes_vec_compressed().ok().filter(|bytes| bytes.len() <= MAX_PACKET)?;
    let signature = key.sign(&signable(seq, &packet));
    Some([&signature.to_bytes()[..], &seq.to_be_bytes(), &packet].concat())
}

fn read_packet(key: &VerifyingKey, body: &[u8]) -> Option<Found> {
    if body.len() > SIGNATURE + STAMP + MAX_PACKET {
        return None;
    }
    let (signature, rest) = body.split_first_chunk::<SIGNATURE>()?;
    let (stamp, packet) = rest.split_first_chunk::<STAMP>()?;
    let seq = i64::from_be_bytes(*stamp);
    key.verify_strict(&signable(seq, packet), &Signature::from_bytes(signature)).ok()?;
    let packet = Packet::parse(packet).ok()?;
    let [answer] = packet.answers.as_slice() else { return None };
    match &answer.rdata {
        RData::NULL(NULL_TYPE, null) => Some(Found { seq, value: null.get_data().to_vec() }),
        _ => None,
    }
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct NostrEvent {
    pub id: String,
    pub author: Vec<u8>,
    pub kind: u16,
    pub created_at: u64,
    pub tags: Vec<Vec<String>>,
    pub content: String,
}

#[derive(uniffi::Record, Clone, Debug, Default)]
pub struct NostrFilter {
    pub kinds: Vec<u16>,
    pub authors: Vec<Vec<u8>>,
    pub tag: Option<NostrTagFilter>,
    pub since: Option<u64>,
    pub limit: u32,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct NostrTagFilter {
    pub letter: String,
    pub values: Vec<String>,
}

#[derive(uniffi::Object)]
pub struct Nostr {
    relays: Vec<Server>,
    proxy: Option<Proxy>,
    tls: tokio_rustls::TlsConnector,
}

#[uniffi::export(async_runtime = "tokio")]
impl Nostr {
    #[uniffi::constructor]
    pub fn new(relays: Vec<String>, proxy: Option<String>) -> Result<Arc<Self>, ShimError> {
        let proxy = proxy.as_deref().map(Proxy::parse).transpose()?;
        Ok(Arc::new(Self { relays: servers(&relays, &["ws", "wss"])?, proxy, tls: Arc::new(web_tls()).into() }))
    }

    pub async fn publish(&self, secret: Vec<u8>, kind: u16, tags: Vec<Vec<String>>, content: String, created_at: u64, work: u8) -> Result<u32, ShimError> {
        let keys = nostr_keys(&secret)?;
        let tags = tags.into_iter().map(Tag::parse).collect::<Result<Vec<_>, _>>().map_err(ShimError::invalid)?;
        let builder = EventBuilder::new(Kind::Custom(kind), content).tags(tags).custom_created_at(Timestamp::from(created_at));
        let event = match NonZeroU8::new(work) {
            None => builder.finalize(&keys),
            Some(work) => {
                let mined = tokio::task::spawn_blocking(move || builder.finalize_unsigned(keys.public_key()).mine(&SingleThreadPow, work).map(|unsigned| (unsigned, keys)))
                    .await
                    .map_err(ShimError::failed)?
                    .map_err(ShimError::failed)?;
                mined.0.finalize(&mined.1)
            }
        }
        .map_err(ShimError::failed)?;
        let accepted = join_all(self.relays.iter().map(|relay| self.publish_to(&relay.url, &event))).await.iter().filter(|ok| **ok).count() as u32;
        if accepted > 0 { Ok(accepted) } else { Err(ShimError::unreachable("no Nostr relay took the event")) }
    }

    pub async fn query(&self, filter: NostrFilter) -> Result<Vec<NostrEvent>, ShimError> {
        let filter = nostr_filter(&filter)?;
        let answers = join_all(self.relays.iter().map(|relay| self.query_one(&relay.url, &filter))).await;
        let mut seen = std::collections::HashSet::new();
        Ok(answers
            .into_iter()
            .flatten()
            .filter(|event| event.verify().is_ok() && event.content.len() <= MAX_CONTENT && seen.insert(event.id))
            .map(|event| NostrEvent {
                id: event.id.to_hex(),
                author: event.pubkey.to_bytes().to_vec(),
                kind: event.kind.as_u16(),
                created_at: event.created_at.as_secs(),
                tags: event.tags.iter().map(|tag| tag.as_slice().to_vec()).collect(),
                content: event.content.clone(),
            })
            .collect())
    }

    pub async fn probe(&self) -> Vec<Probe> {
        join_all(self.relays.iter().map(|relay| async move {
            let started = Instant::now();
            let opened = timeout(WAIT, self.open(&relay.url)).await.ok().flatten().is_some();
            Probe { target: relay.text.clone(), reached: opened, millis: started.elapsed().as_millis() as u64 }
        }))
        .await
    }
}

fn nostr_filter(filter: &NostrFilter) -> Result<Filter, ShimError> {
    let authors = filter.authors.iter().map(|author| nostr::prelude::PublicKey::from_slice(author)).collect::<Result<Vec<_>, _>>().map_err(ShimError::invalid)?;
    let mut built = Filter::new().kinds(filter.kinds.iter().map(|kind| Kind::Custom(*kind))).limit((filter.limit as usize).min(MAX_EVENTS));
    if !authors.is_empty() {
        built = built.authors(authors);
    }
    if let Some(tag) = &filter.tag {
        let letter = tag.letter.parse::<SingleLetterTag>().map_err(ShimError::invalid)?;
        built = built.custom_tags(letter, tag.values.clone());
    }
    if let Some(since) = filter.since {
        built = built.since(Timestamp::from(since));
    }
    Ok(built)
}

type Socket = tokio_websockets::WebSocketStream<Box<dyn Stream>>;

impl Nostr {
    async fn open(&self, url: &Url) -> Option<Socket> {
        let host = url.host_str()?.trim_start_matches('[').trim_end_matches(']');
        let port = url.port_or_known_default()?;
        let stream = proxy::connect(self.proxy.as_ref(), host, port).await.ok()?;
        let stream: Box<dyn Stream> = if url.scheme() == "wss" {
            let name = rustls::pki_types::ServerName::try_from(host.to_owned()).ok()?;
            Box::new(self.tls.connect(name, stream).await.ok()?)
        } else {
            Box::new(stream)
        };
        let (socket, _) = ClientBuilder::from_uri(url.as_str().parse().ok()?).connect_on(stream).await.ok()?;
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
        timeout(WAIT, attempt).await.ok().flatten().unwrap_or(false)
    }

    async fn query_one(&self, url: &Url, filter: &Filter) -> Vec<Event> {
        let attempt = async {
            let mut events = Vec::new();
            let Some(mut socket) = self.open(url).await else { return events };
            let id = SubscriptionId::new(HEXLOWER.encode(&rand_bytes()));
            if socket.send(Message::text(ClientMessage::req(id.clone(), vec![filter.clone()]).as_json())).await.is_err() {
                return events;
            }
            while let Some(Ok(message)) = socket.next().await {
                match message.as_text().map(RelayMessage::from_json) {
                    Some(Ok(RelayMessage::Event { subscription_id, event })) if *subscription_id == id && events.len() < MAX_EVENTS => {
                        events.push(event.into_owned())
                    }
                    Some(Ok(RelayMessage::EndOfStoredEvents(ended) | RelayMessage::Closed { subscription_id: ended, .. })) if *ended == id => break,
                    _ => {}
                }
            }
            let _ = socket.send(Message::text(ClientMessage::close(id).as_json())).await;
            let _ = socket.close().await;
            events
        };
        timeout(WAIT, attempt).await.unwrap_or_default()
    }
}

fn rand_bytes() -> [u8; 8] {
    let mut bytes = [0; 8];
    getrandom::fill(&mut bytes).expect("the system has randomness");
    bytes
}
