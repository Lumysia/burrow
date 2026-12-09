use std::sync::Arc;

use futures_lite::StreamExt;
use n0_mainline::{Dht, MutableItem, SigningKey};
use tokio::task::JoinSet;

use super::{Body, Read, Signed};

pub(crate) const SLOTS: u8 = 16;
const MAX_VALUE: usize = 1000;
const SALT: &[u8] = b"burrow lobby";

pub(crate) fn start(settings: &crate::Settings) -> Option<Arc<Dht>> {
    (settings.dht && (settings.proxy.proxy().is_none() || settings.direct_too))
        .then(|| crate::board::mainline(&settings.bootstrap).ok().map(Arc::new))
        .flatten()
}

fn slot(topic: &[u8; 16], index: u8) -> SigningKey {
    SigningKey::from_bytes(&blake3::derive_key("burrow lobby slot", &[&topic[..], &[index]].concat()))
}

pub(crate) fn fits(signed: &Signed) -> Option<Vec<u8>> {
    let bytes = postcard::to_stdvec(signed).expect("encodes");
    (bytes.len() <= MAX_VALUE).then_some(bytes)
}

fn read(value: &[u8], topic: &[u8; 16], now: u64) -> Option<Read> {
    let Signed { version: 1, body, signature } = crate::strict(value)? else { return None };
    if body.author != *body.host.as_bytes() {
        return None;
    }
    super::accept(body, &signature, topic, now)
}

async fn held(dht: &Dht, topic: &[u8; 16], index: u8, now: u64) -> Vec<Read> {
    let key = slot(topic, index).verifying_key().to_bytes();
    let Ok(mut items) = dht.get_mutable(&key, Some(SALT), None).await else { return Vec::new() };
    let mut found = Vec::new();
    while let Some(item) = items.next().await {
        found.extend(read(item.value(), topic, now));
    }
    found
}

pub(crate) async fn look(dht: &Arc<Dht>, topic: &[u8; 16], now: u64) -> Vec<Read> {
    let mut asks = JoinSet::new();
    for index in 0..SLOTS {
        let (dht, topic) = (dht.clone(), *topic);
        asks.spawn(async move { held(&dht, &topic, index, now).await });
    }
    let mut found = Vec::new();
    while let Some(reads) = asks.join_next().await {
        found.extend(reads.unwrap_or_default());
    }
    found
}

pub(crate) async fn publish(dht: &Dht, body: &Body, value: &[u8], now: u64) -> bool {
    let first = body.host.as_bytes()[0] % SLOTS;
    for step in 0..SLOTS {
        let index = (first + step) % SLOTS;
        let taken = held(dht, &body.topic, index, now).await.iter().any(|read| read.open && read.listing.id != body.host);
        if !taken {
            let item = MutableItem::new(&slot(&body.topic, index), value, body.created as i64, Some(SALT));
            return dht.put_mutable(item, None).await.is_ok();
        }
    }
    false
}
