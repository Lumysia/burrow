use std::collections::BTreeMap;

use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use iroh::{EndpointAddr, EndpointId, RelayUrl};
use serde::{Deserialize, Serialize};

use crate::{Error, PersonId};

mod client;
mod host;

pub(crate) use client::{deposit, fetch, register};
pub(crate) use host::Host;

pub const ALPN: &[u8] = b"burrow/mailbox/1";
pub(crate) const DAY: u64 = 24 * 60 * 60;
pub(crate) const AHEAD: u64 = 7;
pub(crate) const OFFERED: u64 = 30;
const BUCKETS: [usize; 6] = [1 << 10, 4 << 10, 16 << 10, 64 << 10, 256 << 10, 1 << 20];
pub(crate) const MAX_FRAME: usize = (1 << 20) + 64 * 1024;
pub(crate) const MAX_BATCH: usize = 64;
pub(crate) const MAX_OFFERS: usize = 8;
const SCHEME: &str = "burrow-mailbox:";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct MailboxLimits {
    pub total_bytes: u64,
    pub per_sender_bytes: u64,
    pub max_item_bytes: u64,
    pub keep_days: u32,
}

impl Default for MailboxLimits {
    fn default() -> Self {
        Self { total_bytes: 256 << 20, per_sender_bytes: 8 << 20, max_item_bytes: 64 << 10, keep_days: 14 }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Volunteer {
    pub(crate) secret: [u8; 32],
    pub(crate) limits: MailboxLimits,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Used {
    pub(crate) link: String,
    pub(crate) seed: [u8; 32],
    pub(crate) registered: u64,
    pub(crate) friends: u64,
    pub(crate) fetched: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Offer {
    pub(crate) link: String,
    pub(crate) boxes: Vec<(u64, [u8; 32])>,
    pub(crate) token_key: [u8; 32],
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Mailboxes {
    pub(crate) volunteer: Option<Volunteer>,
    pub(crate) used: Vec<Used>,
    pub(crate) offered: BTreeMap<PersonId, Vec<Offer>>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Registration {
    owner: [u8; 32],
    tokens: Vec<[u8; 32]>,
    until: u64,
    signature: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Proof {
    owner: [u8; 32],
    at: u64,
    signature: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
pub(crate) enum Ask {
    Register(Vec<Registration>),
    Deposit { mailbox: [u8; 32], token: [u8; 32], item: Vec<u8> },
    Fetch(Vec<Proof>),
}

#[derive(Serialize, Deserialize)]
pub(crate) enum Answer {
    Done,
    Refused(String),
    Items(Vec<Vec<u8>>),
}

pub fn mailbox_link(id: EndpointId, relay: &RelayUrl) -> String {
    let mut url = url::Url::parse(&format!("{SCHEME}{}", id.to_z32())).expect("a mailbox link");
    url.query_pairs_mut().append_pair("relay", relay.as_str());
    url.to_string()
}

pub(crate) fn read_link(link: &str) -> Result<EndpointAddr, Error> {
    let refused = || Error::Refused("not a mailbox link".into());
    let url = url::Url::parse(link.trim()).map_err(|_| refused())?;
    if url.scheme() != SCHEME.trim_end_matches(':') {
        return Err(refused());
    }
    let id = EndpointId::from_z32(url.path()).map_err(|_| refused())?;
    let relay = url.query_pairs().find(|(k, _)| k == "relay").and_then(|(_, v)| v.parse::<RelayUrl>().ok()).ok_or_else(refused)?;
    Ok(EndpointAddr::new(id).with_relay_url(relay))
}

pub(crate) fn owner(seed: &[u8; 32], day: u64) -> SigningKey {
    SigningKey::from_bytes(&blake3::derive_key("burrow mailbox owner", &[seed.as_slice(), &day.to_be_bytes()].concat()))
}

pub(crate) fn mailbox_of(owner: &VerifyingKey) -> [u8; 32] {
    blake3::derive_key("burrow mailbox id", owner.as_bytes())
}

pub(crate) fn token_key(seed: &[u8; 32], friend: &PersonId) -> [u8; 32] {
    blake3::derive_key("burrow mailbox token key", &[seed.as_slice(), &friend.to_bytes()].concat())
}

pub(crate) fn token(token_key: &[u8; 32], day: u64) -> [u8; 32] {
    blake3::derive_key("burrow mailbox token", &[token_key.as_slice(), &day.to_be_bytes()].concat())
}

pub(crate) fn token_hash(token: &[u8; 32]) -> [u8; 32] {
    blake3::derive_key("burrow mailbox token hash", token)
}

pub(crate) fn offer(used: &Used, friend: &PersonId, today: u64) -> Offer {
    let boxes = (today..today + OFFERED).map(|day| (day, mailbox_of(&owner(&used.seed, day).verifying_key()))).collect();
    Offer { link: used.link.clone(), boxes, token_key: token_key(&used.seed, friend) }
}

fn register_bytes(owner: &[u8; 32], tokens: &[[u8; 32]], until: u64) -> Vec<u8> {
    postcard::to_stdvec(&("burrow mailbox register", owner, tokens, until)).expect("encodes")
}

fn fetch_bytes(owner: &[u8; 32], at: u64) -> Vec<u8> {
    postcard::to_stdvec(&("burrow mailbox fetch", owner, at)).expect("encodes")
}

pub(crate) fn sign_register(key: &SigningKey, tokens: Vec<[u8; 32]>, until: u64) -> Registration {
    let owner = key.verifying_key().to_bytes();
    let signature = key.sign(&register_bytes(&owner, &tokens, until)).to_bytes().to_vec();
    Registration { owner, tokens, until, signature }
}

pub(crate) fn sign_fetch(key: &SigningKey, at: u64) -> Proof {
    let owner = key.verifying_key().to_bytes();
    Proof { owner, at, signature: key.sign(&fetch_bytes(&owner, at)).to_bytes().to_vec() }
}

fn verified(owner: &[u8; 32], message: &[u8], signature: &[u8]) -> Option<VerifyingKey> {
    let key = VerifyingKey::from_bytes(owner).ok()?;
    key.verify(message, &Signature::from_slice(signature).ok()?).ok().map(|()| key)
}

pub(crate) fn pad(item: &[u8]) -> Option<Vec<u8>> {
    let framed = item.len() + 4;
    let size = BUCKETS.iter().copied().find(|b| *b >= framed)?;
    let mut padded = Vec::with_capacity(size);
    padded.extend_from_slice(&(item.len() as u32).to_be_bytes());
    padded.extend_from_slice(item);
    padded.resize(size, 0);
    Some(padded)
}

pub(crate) fn unpad(padded: &[u8]) -> Option<&[u8]> {
    let (length, rest) = padded.split_first_chunk::<4>()?;
    rest.get(..u32::from_be_bytes(*length) as usize)
}

#[cfg(test)]
mod tests;
