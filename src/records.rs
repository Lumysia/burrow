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

use crate::{Error, PersonId, now};

const ROOM_AGE: u64 = 24 * 60 * 60;
pub const PERIOD: u64 = 24 * 60 * 60;
pub const MAX_LETTER: usize = 800;
const MAX_ADDRESS: usize = 900;
const LETTER_AGE: u64 = 30 * 24 * 60 * 60;

pub struct Records {
    dht: Dht,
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

    pub(crate) fn letter(pair: &[u8; 32], period: u64, from: &PersonId) -> Self {
        Self::derive("letter", &[pair.as_slice(), &period.to_be_bytes(), &from.to_bytes()].concat())
    }

    pub fn secret(&self) -> [u8; 32] {
        self.secret
    }

    fn seal(&self, value: &[u8]) -> Result<Vec<u8>, Error> {
        let mut nonce = [0u8; 24];
        getrandom::fill(&mut nonce).map_err(|_| Error::Seal)?;
        let sealed = cipher(&self.seal)
            .encrypt(XNonce::from_slice(&nonce), Payload { msg: value, aad: self.signer.verifying_key().as_bytes() })
            .map_err(|_| Error::Seal)?;
        Ok([&nonce[..], &sealed].concat())
    }

    fn open(&self, sealed: &[u8]) -> Option<Vec<u8>> {
        let (nonce, body) = sealed.split_at_checked(24)?;
        cipher(&self.seal).decrypt(XNonce::from_slice(nonce), Payload { msg: body, aad: self.signer.verifying_key().as_bytes() }).ok()
    }
}

fn cipher(key: &[u8; 32]) -> XChaCha20Poly1305 {
    XChaCha20Poly1305::new(key.into())
}

impl Records {
    pub fn start() -> Result<Self, Error> {
        Ok(Self { dht: Dht::client()? })
    }

    pub fn with_bootstrap(bootstrap: &[String]) -> Result<Self, Error> {
        Ok(Self { dht: Dht::builder().bootstrap(bootstrap).build()? })
    }

    pub async fn publish(&self, key: &RecordKey, value: &[u8]) -> Result<(), Error> {
        let seq = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |t| t.as_micros() as i64);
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
        let value = postcard::to_stdvec(&RoomRecord { host: host.clone(), opened: now() }).expect("encodes");
        self.publish(room, &value).await
    }

    pub async fn find_room(&self, room: &RecordKey) -> Option<EndpointAddr> {
        let record: RoomRecord = crate::strict(&self.read(room).await?)?;
        let now = now();
        (record.opened.saturating_add(ROOM_AGE) >= now && record.opened <= now.saturating_add(ROOM_AGE)).then_some(record.host)
    }

    pub async fn post(&self, pair: &[u8; 32], from: &PersonId, body: &[u8]) -> Result<(), Error> {
        if body.len() > MAX_LETTER {
            return Err(Error::Publish("a letter is too long".into()));
        }
        let value = postcard::to_stdvec(&Letter { sent: now(), body: body.to_vec() }).expect("encodes");
        self.publish(&RecordKey::letter(pair, now() / PERIOD, from), &value).await
    }

    pub async fn letter(&self, pair: &[u8; 32], from: &PersonId) -> Option<Letter> {
        let (now, period) = (now(), now() / PERIOD);
        for period in [period, period.saturating_sub(1)] {
            if let Some(value) = self.read(&RecordKey::letter(pair, period, from)).await
                && let Some(letter) = crate::strict::<Letter>(&value)
                && letter.sent.saturating_add(LETTER_AGE) >= now
                && letter.sent <= now.saturating_add(crate::identity::SKEW)
            {
                return Some(letter);
            }
        }
        None
    }
}

#[derive(Serialize, Deserialize)]
struct RoomRecord {
    host: EndpointAddr,
    opened: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Letter {
    pub sent: u64,
    pub body: Vec<u8>,
}
