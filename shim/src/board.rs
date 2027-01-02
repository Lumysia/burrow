use std::{
    num::NonZeroU8,
    sync::{Arc, LazyLock},
    time::{Duration, Instant},
};

use data_encoding::{Encoding, Specification};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use futures_util::{StreamExt, future::join_all};
use nostr::prelude::{
    EventBuilder, FinalizeEvent, FinalizeUnsignedEvent, Filter, Keys, Kind, SingleLetterTag, SingleThreadPow, Tag, Timestamp,
};
use simple_dns::{CLASS, Name, Packet, ResourceRecord, rdata::RData};
use tokio::sync::mpsc;
use url::Url;

use crate::{
    ShimError,
    proxy::Proxy,
    reading::{Answering, collect},
    relay_line::RelayLine,
};

pub(crate) const WAIT: Duration = Duration::from_secs(8);

pub(crate) fn no_answer() -> String {
    format!("no answer in {} s", WAIT.as_secs())
}

const MAX_PACKET: usize = 1000;
const SIGNATURE: usize = 64;
const STAMP: usize = 8;
const TTL: u32 = 300;
const NULL_TYPE: u16 = 10;
const MAX_EVENTS: usize = 64;
const MAX_PROBE_BODY: usize = 64 << 10;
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

#[uniffi::export]
pub fn ed25519_public_key(seed: Vec<u8>) -> Result<Vec<u8>, ShimError> {
    Ok(signing_key(&seed)?.verifying_key().to_bytes().to_vec())
}

#[uniffi::export]
pub fn nostr_public_key(secret: Vec<u8>) -> Result<Vec<u8>, ShimError> {
    Ok(nostr_keys(&secret)?.public_key().to_bytes().to_vec())
}

pub(crate) async fn round_trip(client: &reqwest::Client, url: Url, is_answer: impl Fn(reqwest::StatusCode) -> bool) -> Option<u64> {
    let mut started = Instant::now();
    for _ in 0..2 {
        started = Instant::now();
        let response = client.get(url.clone()).send().await.ok().filter(|response| is_answer(response.status()))?;
        body(response, MAX_PROBE_BODY).await.ok()?;
    }
    Some(started.elapsed().as_millis() as u64)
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
    answering: Answering,
}

fn servers(texts: &[String], schemes: &[&str]) -> Result<Vec<Server>, ShimError> {
    texts
        .iter()
        .map(|text| {
            Url::parse(text)
                .ok()
                .filter(|url| schemes.contains(&url.scheme()) && url.host_str().is_some())
                .map(|url| Server { text: text.clone(), url, answering: Answering::default() })
                .ok_or_else(|| ShimError::invalid(format!("not a server address: {text}")))
        })
        .collect()
}

pub(crate) async fn body(mut response: reqwest::Response, limit: usize) -> Result<Vec<u8>, ShimError> {
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(ShimError::unreachable)? {
        if body.len() + chunk.len() > limit {
            return Err(ShimError::TooLarge { limit: limit as u64 });
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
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

    pub async fn get(&self, public: Vec<u8>, salt: Option<Vec<u8>>) -> Result<Vec<Found>, ShimError> {
        let public = verifying_key(&public)?;
        let mut items = self.inner.get_mutable(&public, salt.as_deref(), None).await.map_err(ShimError::unreachable)?;
        let mut found = Vec::new();
        while let Some(item) = items.next().await {
            found.push(Found { seq: item.seq(), value: item.value().to_vec() });
        }
        if found.is_empty() && self.nodes().await == 0 {
            return Err(ShimError::unreachable("no DHT node answered"));
        }
        Ok(found)
    }

    pub async fn nodes(&self) -> u64 {
        self.inner.info().await.map(|info| info.routing_table_size() as u64).unwrap_or(0)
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

    pub async fn get(&self, public: Vec<u8>) -> Result<Vec<Found>, ShimError> {
        let public = verifying_key(&public)?;
        let key = VerifyingKey::from_bytes(&public).map_err(ShimError::invalid)?;
        let readings = self.relays.iter().filter_map(|relay| Some((relay, address(&relay.url, &public)?))).map(|(relay, url)| {
            let request = self.client.get(url).send();
            let host = relay.url.host_str().unwrap_or(&relay.text).to_owned();
            relay.answering.read(async move {
                let told = |error: String| format!("{host}: {error}");
                let response = request.await.map_err(|error| told(causes(error)))?;
                if response.status() == reqwest::StatusCode::NOT_FOUND {
                    return Ok(Vec::new());
                }
                let response = response.error_for_status().map_err(|error| told(causes(error)))?;
                let packet = body(response, SIGNATURE + STAMP + MAX_PACKET).await.map_err(|error| told(error.to_string()))?;
                Ok(vec![read_packet(&key, &packet).ok_or_else(|| told("not a signed record".to_owned()))?])
            })
        });
        collect(readings.collect()).await.map_err(ShimError::unreachable)
    }

    pub async fn probe(&self, relay: String) -> Option<u64> {
        let relay = self.relays.iter().find(|known| known.text == relay)?;
        round_trip(&self.client, address(&relay.url, &[0; 32])?, |status| status.is_success() || status == reqwest::StatusCode::NOT_FOUND).await
    }
}

fn causes(error: reqwest::Error) -> String {
    let error = error.without_url();
    let mut told = error.to_string();
    let mut cause = std::error::Error::source(&error);
    while let Some(next) = cause {
        told = format!("{told}: {next}");
        cause = next.source();
    }
    told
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
    relays: Vec<Arc<RelayLine>>,
}

#[uniffi::export(async_runtime = "tokio")]
impl Nostr {
    #[uniffi::constructor]
    pub fn new(relays: Vec<String>, proxy: Option<String>) -> Result<Arc<Self>, ShimError> {
        let proxy = proxy.as_deref().map(Proxy::parse).transpose()?;
        let tls = tokio_rustls::TlsConnector::from(Arc::new(web_tls()));
        let relays = servers(&relays, &["ws", "wss"])?;
        Ok(Arc::new(Self { relays: relays.into_iter().map(|relay| Arc::new(RelayLine::new(relay.text, relay.url, proxy.clone(), tls.clone()))).collect() }))
    }

    pub async fn publish(&self, secret: Vec<u8>, kind: u16, tags: Vec<Vec<String>>, content: String, created_at: u64, work: u8) -> Result<(), ShimError> {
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
        let (stored, mut answers) = mpsc::unbounded_channel();
        for relay in &self.relays {
            let (relay, event, stored) = (relay.clone(), event.clone(), stored.clone());
            tokio::spawn(async move { stored.send(relay.publish(&event).await) });
        }
        drop(stored);
        while let Some(stored) = answers.recv().await {
            if stored {
                return Ok(());
            }
        }
        Err(ShimError::unreachable("no Nostr relay took the event"))
    }

    pub async fn query(&self, filter: NostrFilter) -> Result<Vec<NostrEvent>, ShimError> {
        let filter = nostr_filter(&filter)?;
        let readings = self.relays.iter().map(|relay| {
            let (asked, filter) = (relay.clone(), filter.clone());
            relay.answering.read(async move {
                let events = asked.query(&filter).await?;
                Ok(events.into_iter().filter(|event| event.verify().is_ok() && event.content.len() <= MAX_CONTENT).collect())
            })
        });
        let mut seen = std::collections::HashSet::new();
        Ok(collect(readings.collect())
            .await
            .map_err(ShimError::unreachable)?
            .into_iter()
            .filter(|event| seen.insert(event.id))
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

    pub async fn probe(&self, relay: String) -> Option<u64> {
        let relay = self.relays.iter().find(|known| known.name == relay)?;
        Some(relay.round_trip().await?.as_millis() as u64)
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

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    async fn probe(status: &'static str) -> Option<u64> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let _ = stream.read(&mut [0; 4096]).await;
                let _ = stream.write_all(format!("HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").as_bytes()).await;
            }
        });
        Pkarr::new(vec![url.clone()], None).unwrap().probe(url).await
    }

    #[tokio::test]
    async fn a_read_nobody_answers_tells_why_without_the_slot() {
        let key = SigningKey::from_bytes(&[7; 32]).verifying_key().to_bytes().to_vec();
        let closed = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap().local_addr().unwrap();
        let pkarr = Pkarr::new(vec![format!("http://{closed}")], None).unwrap().get(key.clone()).await.unwrap_err().to_string();
        let nostr = Nostr::new(vec![format!("ws://{closed}")], None).unwrap().query(NostrFilter::default()).await.unwrap_err().to_string();
        for told in [&pkarr, &nostr] {
            assert!(told.starts_with("unreachable: 127.0.0.1: ") && told.contains("refused"), "{told}");
        }
        assert!(!pkarr.contains(&Z32.encode(&key)), "{pkarr}");
    }

    #[tokio::test]
    async fn a_pkarr_relay_that_only_fails_is_not_reachable() {
        assert!(probe("404 Not Found").await.is_some());
        assert!(probe("503 Service Unavailable").await.is_none());
    }
}
