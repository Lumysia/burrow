use std::{future::Future, pin::Pin};

use n0_mainline::SigningKey;

use crate::Error;

mod dht;
mod nostr;

pub(crate) use dht::Dht;
pub use nostr::NOSTR_RELAYS;
pub(crate) use nostr::Nostr;

pub(crate) type Pending<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

pub(crate) struct Found {
    pub(crate) seq: i64,
    pub(crate) value: Vec<u8>,
}

pub(crate) trait Board: Send + Sync {
    fn put<'a>(&'a self, signer: &'a SigningKey, salt: Option<&'a [u8]>, seq: i64, value: &'a [u8]) -> Pending<'a, Result<(), Error>>;

    fn get<'a>(&'a self, signer: &'a [u8; 32], salt: Option<&'a [u8]>) -> Pending<'a, Vec<Found>>;
}
