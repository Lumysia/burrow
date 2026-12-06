use std::time::{SystemTime, UNIX_EPOCH};

use crypto_box::{PublicKey, SecretKey};
use iroh::{EndpointId, Signature};
use rand_core::{OsRng, RngCore};

use crate::{Device, Error, RecordKey, Records};

pub const SLOTS: u8 = 4;

const CONTEXT: &[u8] = b"burrow letter";
pub const MAX_AGE: u64 = 30 * 24 * 60 * 60;
const SKEW: u64 = 24 * 60 * 60;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Letter {
    pub from: EndpointId,
    pub sent: u64,
    pub body: Vec<u8>,
}

pub(crate) fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |t| t.as_secs())
}

pub(crate) fn now_micros() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |t| t.as_micros() as u64)
}

fn slot(to: &EndpointId, index: u8) -> RecordKey {
    RecordKey::derive("mailbox v1", &[to.as_bytes().as_slice(), &[index]].concat())
}

fn signed(to: &EndpointId, sent: u64, body: &[u8]) -> Vec<u8> {
    [CONTEXT, to.as_bytes(), &sent.to_be_bytes(), body].concat()
}

impl Records {
    pub async fn post(&self, from: &Device, to: EndpointId, body: &[u8]) -> Result<(), Error> {
        let sent = now();
        let signature = from.endpoint_secret().sign(&signed(&to, sent, body));
        let letter = [from.endpoint().as_bytes().as_slice(), &signature.to_bytes(), &sent.to_be_bytes(), body].concat();
        let recipient = PublicKey::from(to.as_verifying_key().to_montgomery().to_bytes());
        let sealed = recipient.seal(&mut OsRng, &letter).map_err(|_| Error::Seal)?;
        self.publish(&slot(&to, (OsRng.next_u32() % u32::from(SLOTS)) as u8), &sealed).await
    }

    pub async fn collect(&self, me: &Device) -> Vec<Letter> {
        let secret = SecretKey::from(me.endpoint_secret().as_signing_key().to_scalar_bytes());
        let mut letters = Vec::new();
        for index in 0..SLOTS {
            let Some(sealed) = self.read(&slot(&me.endpoint(), index)).await else {
                continue;
            };
            let Ok(letter) = secret.unseal(&sealed) else {
                continue;
            };
            if let Some(letter) = read_letter(&me.endpoint(), &letter, now()) {
                letters.push(letter);
            }
        }
        letters
    }
}

fn read_letter(to: &EndpointId, letter: &[u8], now: u64) -> Option<Letter> {
    let (from, rest) = letter.split_first_chunk::<32>()?;
    let (signature, rest) = rest.split_first_chunk::<64>()?;
    let (sent, body) = rest.split_first_chunk::<8>()?;
    let sent = u64::from_be_bytes(*sent);
    let from = EndpointId::from_bytes(from).ok()?;
    from.verify(&signed(to, sent, body), &Signature::from_bytes(signature)).ok()?;
    (sent.saturating_add(MAX_AGE) >= now && sent <= now.saturating_add(SKEW)).then(|| Letter { from, sent, body: body.to_vec() })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn letter(from: &Device, to: &EndpointId, sent: u64, body: &[u8]) -> Vec<u8> {
        let signature = from.endpoint_secret().sign(&signed(to, sent, body));
        [from.endpoint().as_bytes().as_slice(), &signature.to_bytes(), &sent.to_be_bytes(), body].concat()
    }

    #[test]
    fn old_and_altered_letters_are_dropped() {
        let (from, to) = (Device::generate(), Device::generate().endpoint());
        let now = 2_000_000_000;
        let fresh = letter(&from, &to, now - 60, b"hi");
        assert_eq!(read_letter(&to, &fresh, now), Some(Letter { from: from.endpoint(), sent: now - 60, body: b"hi".to_vec() }));
        assert_eq!(read_letter(&to, &fresh, now + MAX_AGE), None, "a month later it is a replay");
        assert_eq!(read_letter(&to, &letter(&from, &to, now + 2 * SKEW, b"hi"), now), None, "from the future");
        let mut redated = fresh.clone();
        redated[96..104].copy_from_slice(&now.to_be_bytes());
        assert_eq!(read_letter(&to, &redated, now), None, "the time is signed");
    }
}
