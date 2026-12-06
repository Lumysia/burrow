use std::time::{SystemTime, UNIX_EPOCH};

use argon2::{Algorithm, Argon2, Params, Version};
use chacha20poly1305::{
    KeyInit, XChaCha20Poly1305, XNonce,
    aead::{Aead, Payload},
};
use futures_lite::StreamExt;
use iroh::{EndpointAddr, EndpointId};
use n0_mainline::{Dht, MutableItem, SigningKey};
use serde::{Deserialize, Serialize};

use crate::{Error, now};

const ROOM_AGE: u64 = 24 * 60 * 60;
pub const PERIOD: u64 = 24 * 60 * 60;
pub const MAX_LETTER: usize = 240;
pub const LETTERS: usize = 3;
const PADDED: usize = 930;
const FORMAT: u8 = 1;
const HEADER: usize = 3;
const MAX_ADDRESS: usize = PADDED - HEADER;
const LETTER_AGE: u64 = 30 * 24 * 60 * 60;

fn recovery_record(key: &[u8; 32], day: u64) -> RecordKey {
    let mut material = key.to_vec();
    material.extend_from_slice(&day.to_be_bytes());
    RecordKey::derive("recovery", &material)
}

pub struct Records {
    dht: Dht,
    last: std::sync::atomic::AtomicI64,
}

pub struct RecordKey {
    signer: SigningKey,
    seal: [u8; 32],
    secret: [u8; 32],
}

impl RecordKey {
    pub(crate) fn derive(context: &str, material: &[u8]) -> Self {
        let seed = blake3::derive_key(&format!("burrow {context} signer"), material);
        let seal = blake3::derive_key(&format!("burrow {context} seal"), material);
        let secret = blake3::derive_key(&format!("burrow {context} secret"), material);
        Self { signer: SigningKey::from_bytes(&seed), seal, secret }
    }

    pub fn room(topic: &str, passphrase: &str) -> Self {
        let normalized = passphrase.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
        let salt = blake3::derive_key("burrow room salt", topic.as_bytes());
        let params = Params::new(64 * 1024, 3, 1, Some(32)).expect("valid parameters");
        let mut stretched = [0u8; 32];
        Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
            .hash_password_into(normalized.as_bytes(), &salt, &mut stretched)
            .expect("a 32-byte output");
        Self::derive("room", &stretched)
    }

    pub(crate) fn address(finding: &[u8; 32], period: u64, endpoint: &EndpointId) -> Self {
        Self::derive("address", &[finding.as_slice(), &period.to_be_bytes(), endpoint.as_bytes()].concat())
    }

    pub(crate) fn letter(pair: &[u8; 32], period: u64, from: &EndpointId) -> Self {
        Self::derive("letter", &[pair.as_slice(), &period.to_be_bytes(), from.as_bytes()].concat())
    }

    pub fn secret(&self) -> [u8; 32] {
        self.secret
    }

    fn seal(&self, value: &[u8]) -> Result<Vec<u8>, Error> {
        if value.len() > PADDED - HEADER {
            return Err(Error::Publish("a record is too large".into()));
        }
        let mut padded = vec![0u8; PADDED];
        padded[0] = FORMAT;
        padded[1..HEADER].copy_from_slice(&(value.len() as u16).to_be_bytes());
        padded[HEADER..HEADER + value.len()].copy_from_slice(value);
        let value = padded.as_slice();
        let mut nonce = [0u8; 24];
        getrandom::fill(&mut nonce).map_err(|_| Error::Seal)?;
        let sealed = cipher(&self.seal)
            .encrypt(&XNonce::from(nonce), Payload { msg: value, aad: self.signer.verifying_key().as_bytes() })
            .map_err(|_| Error::Seal)?;
        Ok([&nonce[..], &sealed].concat())
    }

    fn open(&self, sealed: &[u8]) -> Option<Vec<u8>> {
        let (nonce, body) = sealed.split_at_checked(24)?;
        let padded = cipher(&self.seal)
            .decrypt(&XNonce::try_from(nonce).ok()?, Payload { msg: body, aad: self.signer.verifying_key().as_bytes() })
            .ok()?;
        let ([format, high, low], rest) = padded.split_first_chunk::<HEADER>()?;
        if *format != FORMAT {
            return None;
        }
        rest.get(..usize::from(u16::from_be_bytes([*high, *low]))).map(<[u8]>::to_vec)
    }
}

fn cipher(key: &[u8; 32]) -> XChaCha20Poly1305 {
    XChaCha20Poly1305::new(key.into())
}

impl Records {
    pub fn start() -> Result<Self, Error> {
        Ok(Self { dht: Dht::client()?, last: Default::default() })
    }

    pub fn with_bootstrap(bootstrap: &[String]) -> Result<Self, Error> {
        Ok(Self { dht: Dht::builder().bootstrap(bootstrap).build()?, last: Default::default() })
    }

    pub async fn publish(&self, key: &RecordKey, value: &[u8]) -> Result<(), Error> {
        let seconds = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |t| t.as_secs() as i64);
        let wanted = seconds * 1_000_000 + (u32::from_le_bytes(crate::suite::random()) % 1_000_000) as i64;
        let seq = self.last.fetch_max(wanted, std::sync::atomic::Ordering::Relaxed).max(wanted - 1) + 1;
        self.last.fetch_max(seq, std::sync::atomic::Ordering::Relaxed);
        let item = MutableItem::new(&key.signer, &key.seal(value)?, seq, None);
        self.dht.put_mutable(item, None).await.map_err(|e| Error::Publish(e.to_string()))?;
        Ok(())
    }

    pub async fn read(&self, key: &RecordKey) -> Option<Vec<u8>> {
        let mut items = self.dht.get_mutable(key.signer.verifying_key().as_bytes(), None, None).await.ok()?;
        let mut newest: Option<MutableItem> = None;
        let latest = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |t| t.as_micros() as i64) + 86_400_000_000;
        while let Some(item) = items.next().await {
            if item.seq() > latest {
                continue;
            }
            if newest.as_ref().is_none_or(|n| (item.seq(), item.value()) > (n.seq(), n.value())) {
                newest = Some(item);
            }
        }
        key.open(newest?.value())
    }

    pub async fn announce_recovery(&self, key: &[u8; 32], day: u64, to: &crate::PersonId, at: &EndpointAddr) -> Result<(), Error> {
        let value = postcard::to_stdvec(&(FORMAT, to, at)).map_err(|_| Error::Seal)?;
        self.publish(&recovery_record(key, day), &value).await
    }

    pub async fn find_recovery(&self, key: &[u8; 32], day: u64) -> Option<(crate::PersonId, EndpointAddr)> {
        let value = self.read(&recovery_record(key, day)).await?;
        let (format, to, at): (u8, crate::PersonId, EndpointAddr) = crate::strict(&value)?;
        (format == FORMAT).then_some((to, at))
    }

    pub async fn publish_address(&self, finding: &[u8; 32], addr: &EndpointAddr) -> Result<(), Error> {
        let mut addr = addr.clone();
        let mut value = postcard::to_stdvec(&addr).expect("encodes");
        while value.len() > MAX_ADDRESS && addr.addrs.pop_last().is_some() {
            value = postcard::to_stdvec(&addr).expect("encodes");
        }
        self.publish(&RecordKey::address(finding, now() / PERIOD, &addr.id), &value).await
    }

    pub async fn find_address(&self, finding: &[u8; 32], endpoint: &EndpointId) -> Option<EndpointAddr> {
        let period = now() / PERIOD;
        for period in [period, period.saturating_sub(1)] {
            if let Some(value) = self.read(&RecordKey::address(finding, period, endpoint)).await
                && let Some(addr) = crate::strict::<EndpointAddr>(&value)
                && addr.id == *endpoint
            {
                return Some(addr);
            }
        }
        None
    }

    pub async fn open_room(&self, room: &RecordKey, host: &EndpointAddr) -> Result<(), Error> {
        let value = postcard::to_stdvec(&RoomRecord { version: 1, host: host.clone(), opened: now(), signature: None }).expect("encodes");
        self.publish(room, &value).await
    }

    pub async fn find_room(&self, room: &RecordKey) -> Option<EndpointAddr> {
        let record: RoomRecord = crate::strict(&self.read(room).await?)?;
        let now = now();
        (record.opened.saturating_add(ROOM_AGE) >= now && record.opened <= now.saturating_add(ROOM_AGE)).then_some(record.host)
    }

    pub async fn post(&self, pair: &[u8; 32], from: &EndpointId, letters: &[Letter]) -> Result<(), Error> {
        let value = postcard::to_stdvec(letters).expect("encodes");
        self.publish(&RecordKey::letter(pair, now() / PERIOD, from), &value).await
    }

    pub async fn letters(&self, pair: &[u8; 32], from: &EndpointId) -> Vec<Letter> {
        let (now, period) = (now(), now() / PERIOD);
        let mut found: Vec<Letter> = Vec::new();
        for period in [period, period.saturating_sub(1)] {
            if let Some(value) = self.read(&RecordKey::letter(pair, period, from)).await
                && let Some(letters) = crate::strict::<Vec<Letter>>(&value)
            {
                for letter in letters {
                    if letter.sent.saturating_add(LETTER_AGE) >= now
                        && letter.sent <= now.saturating_add(crate::identity::SKEW)
                        && !found.iter().any(|l| l.number == letter.number)
                    {
                        found.push(letter);
                    }
                }
            }
        }
        found.sort_by_key(|l| l.number);
        found
    }
}

#[derive(Serialize, Deserialize)]
struct RoomRecord {
    version: u8,
    host: EndpointAddr,
    opened: u64,
    signature: Option<Vec<u8>>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Letter {
    pub number: u64,
    pub sent: u64,
    pub body: Vec<u8>,
}
