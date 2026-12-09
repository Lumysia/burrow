use std::time::{SystemTime, UNIX_EPOCH};

use argon2::{Algorithm, Argon2, Params, Version};
use chacha20poly1305::{
    KeyInit, XChaCha20Poly1305, XNonce,
    aead::{Aead, Payload},
};
use futures_util::future::join_all;
use iroh::{EndpointAddr, EndpointId};
use n0_mainline::SigningKey;
use serde::{Deserialize, Serialize};

use crate::{
    Error, PersonId, RecoveryKey, RecoverySecret,
    board::{Board, Dht, Found, Nostr, Slot},
    now,
};

const ROOM_AGE: u64 = 24 * 60 * 60;
pub const PERIOD: u64 = 24 * 60 * 60;
pub const MAX_LETTER: usize = 240;
const FALLBACK: [u8; 2] = [0xB7, b'D'];

pub(crate) fn fallback_letter(id: &[u8; 16], text: &str) -> Option<Vec<u8>> {
    let body = [FALLBACK.as_slice(), id, text.as_bytes()].concat();
    (body.len() <= MAX_LETTER).then_some(body)
}

pub fn letter_item(body: &[u8]) -> Option<([u8; 16], &[u8])> {
    let (id, text) = body.strip_prefix(FALLBACK.as_slice())?.split_first_chunk::<16>()?;
    Some((*id, text))
}
pub const LETTERS: usize = 3;
const PADDED: usize = 930;
const FORMAT: u8 = 1;
const HEADER: usize = 3;
const MAX_ADDRESS: usize = PADDED - HEADER;
const LETTER_AGE: u64 = 30 * 24 * 60 * 60;
const DOOR_DEVICES: usize = 16;

pub struct Records {
    boards: Vec<Box<dyn Board>>,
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

    pub(crate) fn door(ticket: &[u8; 32], period: u64) -> Self {
        Self::derive("door", &[ticket.as_slice(), &period.to_be_bytes()].concat())
    }

    pub(crate) fn code(code: &crate::FriendCode, period: u64) -> Self {
        Self::derive("friend code", &[code.as_slice(), &period.to_be_bytes()].concat())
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

    pub(crate) fn signer(&self) -> &SigningKey {
        &self.signer
    }

    pub(crate) fn slot(&self) -> Slot<'_> {
        Slot { signer: self.public(), seal: &self.seal, salt: None, shared: Some(&self.signer) }
    }

    pub(crate) fn public(&self) -> [u8; 32] {
        self.signer.verifying_key().to_bytes()
    }

    pub(crate) fn seal(&self, value: &[u8]) -> Result<Vec<u8>, Error> {
        seal_value(&self.seal, self.signer.verifying_key().as_bytes(), value)
    }

    pub(crate) fn open(&self, sealed: &[u8]) -> Option<Vec<u8>> {
        open_value(&self.seal, self.signer.verifying_key().as_bytes(), sealed)
    }
}

fn seal_value(seal: &[u8; 32], signer: &[u8; 32], value: &[u8]) -> Result<Vec<u8>, Error> {
    if value.len() > PADDED - HEADER {
        return Err(Error::Publish("a record is too large".into()));
    }
    let mut padded = vec![0u8; PADDED];
    padded[0] = FORMAT;
    padded[1..HEADER].copy_from_slice(&(value.len() as u16).to_be_bytes());
    padded[HEADER..HEADER + value.len()].copy_from_slice(value);
    let mut nonce = [0u8; 24];
    getrandom::fill(&mut nonce).map_err(|_| Error::Seal)?;
    let sealed = cipher(seal).encrypt(&XNonce::from(nonce), Payload { msg: &padded, aad: signer }).map_err(|_| Error::Seal)?;
    Ok([&nonce[..], &sealed].concat())
}

fn open_value(seal: &[u8; 32], signer: &[u8; 32], sealed: &[u8]) -> Option<Vec<u8>> {
    let (nonce, body) = sealed.split_at_checked(24)?;
    let padded = cipher(seal).decrypt(&XNonce::try_from(nonce).ok()?, Payload { msg: body, aad: signer }).ok()?;
    let ([format, high, low], rest) = padded.split_first_chunk::<HEADER>()?;
    if *format != FORMAT {
        return None;
    }
    rest.get(..usize::from(u16::from_be_bytes([*high, *low]))).map(<[u8]>::to_vec)
}

pub(crate) fn address_value(addr: &EndpointAddr) -> Vec<u8> {
    let mut addr = addr.clone();
    let mut value = postcard::to_stdvec(&addr).expect("encodes");
    while value.len() > MAX_ADDRESS && addr.addrs.pop_last().is_some() {
        value = postcard::to_stdvec(&addr).expect("encodes");
    }
    value
}

pub(crate) fn open_address(key: &RecordKey, sealed: &[u8], endpoint: &EndpointId) -> Option<EndpointAddr> {
    crate::strict::<EndpointAddr>(&key.open(sealed)?).filter(|addr| addr.id == *endpoint)
}

pub(crate) fn recovery_signer(seed: &[u8; 32]) -> [u8; 32] {
    SigningKey::from_bytes(seed).verifying_key().to_bytes()
}

fn cipher(key: &[u8; 32]) -> XChaCha20Poly1305 {
    XChaCha20Poly1305::new(key.into())
}

impl Records {
    pub(crate) async fn probe(&self) -> Vec<crate::board::Probe> {
        join_all(self.boards.iter().map(|board| board.probe())).await.into_iter().flatten().collect()
    }

    pub fn start() -> Result<Self, Error> {
        Self::with_bootstrap(&[])
    }

    pub fn with_bootstrap(bootstrap: &[String]) -> Result<Self, Error> {
        Ok(Self::on(vec![Box::new(Dht::start(bootstrap)?)]))
    }

    pub fn on_nostr(relays: &[String], proxy: crate::Route) -> Result<Self, Error> {
        Ok(Self::on(vec![Box::new(Nostr::new(relays, proxy)?)]))
    }

    pub(crate) fn on(boards: Vec<Box<dyn Board>>) -> Self {
        Self { boards, last: Default::default() }
    }

    async fn put(&self, slot: &Slot<'_>, key: &SigningKey, value: &[u8]) -> Result<(), Error> {
        let seq = self.next_seq();
        let results = join_all(self.boards.iter().map(|board| board.put(slot, key, seq, value))).await;
        let mut failure = None;
        for result in results {
            match result {
                Ok(()) => return Ok(()),
                Err(error) => failure = Some(error),
            }
        }
        Err(failure.unwrap_or_else(|| Error::Publish("nowhere to publish".into())))
    }

    fn next_seq(&self) -> i64 {
        let seconds = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |t| t.as_secs() as i64);
        let wanted = seconds * 1_000_000 + (u32::from_le_bytes(crate::suite::random()) % 1_000_000) as i64;
        let seq = self.last.fetch_max(wanted, std::sync::atomic::Ordering::Relaxed).max(wanted - 1) + 1;
        self.last.fetch_max(seq, std::sync::atomic::Ordering::Relaxed);
        seq
    }

    pub async fn publish(&self, key: &RecordKey, value: &[u8]) -> Result<(), Error> {
        self.put(&key.slot(), &key.signer, &key.seal(value)?).await
    }

    pub async fn read(&self, key: &RecordKey) -> Option<Vec<u8>> {
        let newest = self.newest(&key.slot()).await?;
        key.open(&newest.value)
    }

    async fn newest(&self, slot: &Slot<'_>) -> Option<Found> {
        let latest = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |t| t.as_micros() as i64) + 86_400_000_000;
        join_all(self.boards.iter().map(|board| board.get(slot)))
            .await
            .into_iter()
            .flatten()
            .filter(|found| found.seq <= latest)
            .max_by(|a, b| (a.seq, &a.value).cmp(&(b.seq, &b.value)))
    }

    pub async fn announce_recovery(
        &self,
        secret: &RecoverySecret,
        day: u64,
        to: &PersonId,
        rollover: &[u8; 32],
        at: &EndpointAddr,
    ) -> Result<(), Error> {
        let signer = SigningKey::from_bytes(&secret.signer);
        let value = postcard::to_stdvec(&(FORMAT, to, rollover, at)).map_err(|_| Error::Seal)?;
        let sealed = seal_value(&secret.seal, signer.verifying_key().as_bytes(), &value)?;
        let salt = day.to_be_bytes();
        let slot = Slot { signer: signer.verifying_key().to_bytes(), seal: &secret.seal, salt: Some(&salt), shared: None };
        self.put(&slot, &signer, &sealed).await
    }

    pub async fn find_recovery(&self, key: &RecoveryKey, day: u64) -> Option<(PersonId, [u8; 32], EndpointAddr)> {
        let salt = day.to_be_bytes();
        let newest = self.newest(&Slot { signer: key.signer, seal: &key.seal, salt: Some(&salt), shared: None }).await?;
        let value = open_value(&key.seal, &key.signer, &newest.value)?;
        let (format, to, rollover, at): (u8, PersonId, [u8; 32], EndpointAddr) = crate::strict(&value)?;
        (format == FORMAT).then_some((to, rollover, at))
    }

    pub async fn publish_address(&self, finding: &[u8; 32], addr: &EndpointAddr) -> Result<(), Error> {
        self.publish(&RecordKey::address(finding, now() / PERIOD, &addr.id), &address_value(addr)).await
    }

    pub async fn find_address(&self, finding: &[u8; 32], endpoint: &EndpointId) -> Option<EndpointAddr> {
        let period = now() / PERIOD;
        for period in [period, period.saturating_sub(1)] {
            let key = RecordKey::address(finding, period, endpoint);
            if let Some(found) = self.newest(&key.slot()).await
                && let Some(addr) = open_address(&key, &found.value, endpoint)
            {
                return Some(addr);
            }
        }
        None
    }

    pub async fn publish_door(&self, ticket: &[u8; 32], devices: &[EndpointId]) -> Result<(), Error> {
        let devices: Vec<EndpointId> = devices.iter().take(DOOR_DEVICES).copied().collect();
        let value = postcard::to_stdvec(&devices).map_err(|_| Error::Seal)?;
        self.publish(&RecordKey::door(ticket, now() / PERIOD), &value).await
    }

    pub async fn find_door(&self, ticket: &[u8; 32]) -> Vec<EndpointId> {
        let period = now() / PERIOD;
        for period in [period, period.saturating_sub(1)] {
            if let Some(devices) = self.read(&RecordKey::door(ticket, period)).await.and_then(|v| crate::strict::<Vec<EndpointId>>(&v)) {
                return devices.into_iter().take(DOOR_DEVICES).collect();
            }
        }
        Vec::new()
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
