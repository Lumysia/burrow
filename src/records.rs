use std::time::{SystemTime, UNIX_EPOCH};

use argon2::{Algorithm, Argon2, Params, Version};
use chacha20poly1305::{
    KeyInit, XChaCha20Poly1305, XNonce,
    aead::{Aead, Payload},
};
use futures_lite::StreamExt;
use iroh::EndpointId;
use n0_mainline::{Dht, MutableItem, SigningKey};

use crate::{Device, Error};

const ROOM_HOST: &[u8] = b"burrow room host";
const ROOM_AGE: u64 = 24 * 60 * 60;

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

    pub async fn open_room(&self, room: &RecordKey, host: &Device) -> Result<(), Error> {
        let opened = crate::mailbox::now();
        let signature = host.endpoint_secret().sign(&room_signed(room, opened, &host.endpoint()));
        let value = [host.endpoint().as_bytes().as_slice(), &opened.to_be_bytes(), &signature.to_bytes()].concat();
        self.publish(room, &value).await
    }

    pub async fn find_room(&self, room: &RecordKey) -> Option<EndpointId> {
        let value = self.read(room).await?;
        let (host, rest) = value.split_first_chunk::<32>()?;
        let (opened, signature) = rest.split_first_chunk::<8>()?;
        let host = EndpointId::from_bytes(host).ok()?;
        let opened = u64::from_be_bytes(*opened);
        let signature = iroh::Signature::from_bytes(signature.try_into().ok()?);
        host.verify(&room_signed(room, opened, &host), &signature).ok()?;
        let now = crate::mailbox::now();
        (opened.saturating_add(ROOM_AGE) >= now && opened <= now.saturating_add(ROOM_AGE)).then_some(host)
    }
}

fn room_signed(room: &RecordKey, opened: u64, host: &EndpointId) -> Vec<u8> {
    [ROOM_HOST, room.signer.verifying_key().as_bytes().as_slice(), &opened.to_be_bytes(), host.as_bytes()].concat()
}
