use std::{sync::LazyLock, time::Instant};

use data_encoding::{Encoding, Specification};
use ed25519_dalek::{Signature, Signer};
use futures_util::future::join_all;
use n0_mainline::SigningKey;
use simple_dns::{CLASS, Name, Packet, ResourceRecord, rdata::RData};
use tokio::sync::OnceCell;
use url::Url;

use super::{Board, Found, Pending, Probe, Slot};
use crate::{Error, Route, proxy::Bridge};

pub const PKARR_RELAYS: [&str; 2] = ["https://pkarr.pubky.app", "https://pkarr.pubky.org"];
const MAX_PACKET: usize = 1000;
const SIGNATURE: usize = 64;
const STAMP: usize = 8;
const TTL: u32 = 300;
const NULL_TYPE: u16 = 10;

static Z32: LazyLock<Encoding> = LazyLock::new(|| {
    let mut spec = Specification::new();
    spec.symbols.push_str("ybndrfg8ejkmcpqxot1uwisza345h769");
    spec.encoding().expect("z-base-32")
});

pub(crate) struct Pkarr {
    relays: Vec<Url>,
    route: Route,
    client: OnceCell<Option<(Bridge, reqwest::Client)>>,
}

impl Pkarr {
    pub(crate) fn new(relays: &[String], route: Route) -> Result<Self, Error> {
        let relays = relays
            .iter()
            .map(|text| {
                Url::parse(text)
                    .ok()
                    .filter(|url| matches!(url.scheme(), "http" | "https") && url.host_str().is_some())
                    .ok_or_else(|| Error::Relay(text.clone()))
            })
            .collect::<Result<_, _>>()?;
        Ok(Self { relays, route, client: OnceCell::new() })
    }

    async fn client(&self) -> Option<&reqwest::Client> {
        let held = self
            .client
            .get_or_init(|| async {
                let bridge = Bridge::start(self.route.clone(), None).await.ok()?;
                let client = crate::node::web_client(Some(bridge.url()))?;
                Some((bridge, client))
            })
            .await;
        held.as_ref().map(|(_, client)| client)
    }

    async fn fetch(&self, relay: &Url, key: &[u8; 32]) -> Option<reqwest::Response> {
        let client = self.client().await?;
        client.get(address(relay, key)?).send().await.ok()
    }
}

fn address(relay: &Url, key: &[u8; 32]) -> Option<Url> {
    let mut url = relay.clone();
    url.path_segments_mut().ok()?.pop_if_empty().push(&Z32.encode(key));
    Some(url)
}

fn answers(status: reqwest::StatusCode) -> bool {
    status.is_success() || status == reqwest::StatusCode::NOT_FOUND
}

fn relay_key(slot: &Slot) -> Option<SigningKey> {
    let shared = slot.shared?;
    let mut hasher = blake3::Hasher::new_derive_key("burrow pkarr signer");
    hasher.update(&shared.to_bytes());
    if let Some(salt) = slot.salt {
        hasher.update(&(salt.len() as u64).to_be_bytes());
        hasher.update(salt);
    }
    Some(SigningKey::from_bytes(hasher.finalize().as_bytes()))
}

fn signable(stamp: i64, packet: &[u8]) -> Vec<u8> {
    let mut bytes = format!("3:seqi{stamp}e1:v{}:", packet.len()).into_bytes();
    bytes.extend_from_slice(packet);
    bytes
}

fn packet(value: &[u8]) -> Option<Vec<u8>> {
    let mut packet = Packet::new_reply(0);
    let data = RData::NULL(NULL_TYPE, simple_dns::rdata::NULL::new(value).ok()?);
    packet.answers.push(ResourceRecord::new(Name::new_unchecked(""), CLASS::IN, TTL, data));
    packet.build_bytes_vec_compressed().ok().filter(|bytes| bytes.len() <= MAX_PACKET)
}

fn value(packet: &[u8]) -> Option<Vec<u8>> {
    let packet = Packet::parse(packet).ok()?;
    let [answer] = packet.answers.as_slice() else { return None };
    match &answer.rdata {
        RData::NULL(NULL_TYPE, null) => Some(null.get_data().to_vec()),
        _ => None,
    }
}

fn payload(key: &SigningKey, stamp: i64, value: &[u8]) -> Option<Vec<u8>> {
    let packet = packet(value)?;
    let signature = key.sign(&signable(stamp, &packet));
    Some([&signature.to_bytes()[..], &stamp.to_be_bytes(), &packet].concat())
}

fn read(key: &SigningKey, body: &[u8]) -> Option<Found> {
    if body.len() > SIGNATURE + STAMP + MAX_PACKET {
        return None;
    }
    let (signature, rest) = body.split_first_chunk::<SIGNATURE>()?;
    let (stamp, packet) = rest.split_first_chunk::<STAMP>()?;
    let seq = i64::from_be_bytes(*stamp);
    let signature = Signature::from_bytes(signature);
    key.verifying_key().verify_strict(&signable(seq, packet), &signature).ok()?;
    Some(Found { seq, value: value(packet)? })
}

impl Board for Pkarr {
    fn put<'a>(&'a self, slot: &'a Slot<'a>, _key: &'a SigningKey, seq: i64, value: &'a [u8]) -> Pending<'a, Result<(), Error>> {
        Box::pin(async move {
            let key = relay_key(slot).ok_or_else(|| Error::Publish("readers cannot find this record on a pkarr relay".into()))?;
            let body = payload(&key, seq, value).ok_or_else(|| Error::Publish("a record is too large for a pkarr relay".into()))?;
            let client = self.client().await.ok_or_else(|| Error::Network("no HTTP client for pkarr relays".into()))?;
            let public = key.verifying_key().to_bytes();
            let sent = join_all(self.relays.iter().filter_map(|relay| address(relay, &public)).map(|url| {
                let request = client.put(url).body(body.clone()).send();
                async move { request.await.is_ok_and(|response| response.status().is_success()) }
            }))
            .await;
            if sent.contains(&true) { Ok(()) } else { Err(Error::Network("no pkarr relay took the record".into())) }
        })
    }

    fn get<'a>(&'a self, slot: &'a Slot<'a>) -> Pending<'a, Vec<Found>> {
        Box::pin(async move {
            let Some(key) = relay_key(slot) else { return Vec::new() };
            let public = key.verifying_key().to_bytes();
            let answers = join_all(self.relays.iter().map(|relay| async {
                let response = self.fetch(relay, &public).await.filter(|response| response.status().is_success())?;
                let body = response.bytes().await.ok()?;
                read(&key, &body)
            }))
            .await;
            answers.into_iter().flatten().collect()
        })
    }

    fn probe(&self) -> Pending<'_, Vec<Probe>> {
        Box::pin(async move {
            join_all(self.relays.iter().map(|relay| async move {
                let started = Instant::now();
                let answer = self.fetch(relay, &crate::suite::random::<32>()).await;
                let ms = started.elapsed().as_millis() as u64;
                let (reached, note) = match answer {
                    Some(response) => (answers(response.status()), format!("answered {}", response.status())),
                    None => (false, "no answer within 8 s".into()),
                };
                Probe { target: relay.to_string(), reached, ms, note }
            }))
            .await
        })
    }
}

#[cfg(test)]
#[path = "pkarr_tests.rs"]
pub(crate) mod tests;
