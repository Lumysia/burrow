use std::sync::Arc;

use futures_util::future::join_all;
use n0_mainline::SigningKey;
use tokio::task::JoinSet;

use super::{Body, Read, Signed};
use crate::board::{Board, Dht, Pkarr, Slot};

pub(crate) const SLOTS: u8 = 16;
const MAX_VALUE: usize = 1000;
const SALT: &[u8] = b"burrow lobby";
const UNSEALED: [u8; 32] = [0; 32];

pub(crate) type Boards = Arc<Vec<Box<dyn Board>>>;

pub(crate) fn start(settings: &crate::Settings) -> Option<Boards> {
    let mut boards: Vec<Box<dyn Board>> = Vec::new();
    if settings.dht && (settings.proxy.proxy().is_none() || settings.direct_too) {
        boards.extend(Dht::start(&settings.bootstrap).ok().map(|dht| Box::new(dht) as Box<dyn Board>));
    }
    if !settings.pkarr.is_empty() {
        boards.extend(Pkarr::new(&settings.pkarr, settings.proxy.clone()).ok().map(|pkarr| Box::new(pkarr) as Box<dyn Board>));
    }
    (!boards.is_empty()).then(|| Arc::new(boards))
}

fn key(topic: &[u8; 16], index: u8) -> SigningKey {
    SigningKey::from_bytes(&blake3::derive_key("burrow lobby slot", &[&topic[..], &[index]].concat()))
}

fn slot(key: &SigningKey) -> Slot<'_> {
    Slot { signer: key.verifying_key().to_bytes(), seal: &UNSEALED, salt: Some(SALT), shared: Some(key) }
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

async fn held(boards: &Boards, topic: &[u8; 16], index: u8, now: u64) -> Vec<Read> {
    let key = key(topic, index);
    let slot = slot(&key);
    join_all(boards.iter().map(|board| board.get(&slot)))
        .await
        .into_iter()
        .flatten()
        .filter_map(|found| read(&found.value, topic, now))
        .collect()
}

pub(crate) async fn look(boards: &Boards, topic: &[u8; 16], now: u64) -> Vec<Read> {
    let mut asks = JoinSet::new();
    for index in 0..SLOTS {
        let (boards, topic) = (boards.clone(), *topic);
        asks.spawn(async move { held(&boards, &topic, index, now).await });
    }
    let mut found = Vec::new();
    while let Some(reads) = asks.join_next().await {
        found.extend(reads.unwrap_or_default());
    }
    found
}

pub(crate) async fn publish(boards: &Boards, body: &Body, value: &[u8], now: u64) -> bool {
    let first = body.host.as_bytes()[0] % SLOTS;
    for step in 0..SLOTS {
        let index = (first + step) % SLOTS;
        let taken = held(boards, &body.topic, index, now).await.iter().any(|read| read.open && read.listing.id != body.host);
        if !taken {
            let key = key(&body.topic, index);
            let slot = slot(&key);
            let put = join_all(boards.iter().map(|board| board.put(&slot, &key, body.created as i64, value))).await;
            return put.iter().any(Result::is_ok);
        }
    }
    false
}
