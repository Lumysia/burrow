use std::{future::Future, pin::Pin};

use ed25519_dalek::{Signature, Signer, VerifyingKey};
use n0_mainline::SigningKey;
use serde::{Deserialize, Serialize};

use crate::Error;

mod dht;
mod nostr;
mod pkarr;

pub(crate) use dht::Dht;
pub use nostr::NOSTR_RELAYS;
pub(crate) use nostr::Nostr;
pub use pkarr::PKARR_RELAYS;
pub(crate) use pkarr::Pkarr;
#[cfg(test)]
pub(crate) use pkarr::tests::local_relay as local_pkarr_relay;

pub(crate) type Pending<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

pub(crate) struct Found {
    pub(crate) seq: i64,
    pub(crate) value: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Signed {
    pub(crate) seq: i64,
    pub(crate) value: Vec<u8>,
    signature: Vec<u8>,
}

impl Signed {
    pub(crate) fn new(signer: &SigningKey, salt: Option<&[u8]>, seq: i64, value: &[u8]) -> Self {
        let signature = signer.sign(&message(salt, seq, value)).to_bytes().to_vec();
        Self { seq, value: value.to_vec(), signature }
    }

    pub(crate) fn verify(&self, signer: &[u8; 32], salt: Option<&[u8]>) -> bool {
        let Ok(signature) = Signature::from_slice(&self.signature) else { return false };
        VerifyingKey::from_bytes(signer).is_ok_and(|key| key.verify_strict(&message(salt, self.seq, &self.value), &signature).is_ok())
    }
}

fn message(salt: Option<&[u8]>, seq: i64, value: &[u8]) -> Vec<u8> {
    postcard::to_stdvec(&("burrow record", salt, seq, value)).expect("encodes")
}

pub(crate) struct Slot<'a> {
    pub(crate) signer: [u8; 32],
    pub(crate) seal: &'a [u8; 32],
    pub(crate) salt: Option<&'a [u8]>,
    pub(crate) shared: Option<&'a SigningKey>,
}

pub(crate) trait Board: Send + Sync {
    fn put<'a>(&'a self, slot: &'a Slot<'a>, key: &'a SigningKey, seq: i64, value: &'a [u8]) -> Pending<'a, Result<(), Error>>;

    fn get<'a>(&'a self, slot: &'a Slot<'a>) -> Pending<'a, Vec<Found>>;

    fn probe(&self) -> Pending<'_, Vec<Probe>>;
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct Probe {
    pub target: String,
    pub reached: bool,
    pub ms: u64,
    pub note: String,
}
