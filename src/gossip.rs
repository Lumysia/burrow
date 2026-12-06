use std::{
    collections::HashMap,
    sync::Mutex,
    time::{Duration, Instant},
};

use iroh::{EndpointAddr, EndpointId};
use serde::{Deserialize, Serialize};
use tokio::sync::Notify;

use crate::{
    RecordKey,
    board::Signed,
    now,
    records::{PERIOD, address_value, open_address},
};

pub(crate) const MAX_POINTERS: usize = 32;
const HELD: usize = 1024;
const KEEP: Duration = Duration::from_secs(2 * PERIOD);
pub(crate) const ASK_TIME: Duration = Duration::from_secs(2);

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Pointer {
    signer: [u8; 32],
    signed: Signed,
}

impl Pointer {
    pub(crate) fn own(finding: &[u8; 32], addr: &EndpointAddr) -> Option<Self> {
        let key = RecordKey::address(finding, now() / PERIOD, &addr.id);
        let seq = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).ok()?.as_micros() as i64;
        let sealed = key.seal(&address_value(addr)).ok()?;
        Some(Self { signer: key.public(), signed: Signed::new(key.signer(), None, seq, &sealed) })
    }
}

#[derive(Default)]
pub(crate) struct Gossip {
    held: Mutex<HashMap<[u8; 32], (Signed, Instant)>>,
    arrived: Notify,
}

pub(crate) fn wanted(finding: &[u8; 32], endpoint: &EndpointId) -> Vec<RecordKey> {
    let period = now() / PERIOD;
    [period, period.saturating_sub(1)].iter().map(|p| RecordKey::address(finding, *p, endpoint)).collect()
}

impl Gossip {
    pub(crate) fn take(&self, pointers: Vec<Pointer>) {
        let mut held = self.held.lock().expect("held");
        held.retain(|_, (_, at)| at.elapsed() < KEEP);
        for Pointer { signer, signed } in pointers.into_iter().take(MAX_POINTERS) {
            let newer = held.get(&signer).is_none_or(|(known, _)| signed.seq > known.seq);
            let room = held.len() < HELD || held.contains_key(&signer);
            if newer && room && signed.verify(&signer, None) {
                held.insert(signer, (signed, Instant::now()));
            }
        }
        drop(held);
        self.arrived.notify_waiters();
    }

    pub(crate) fn answer(&self, wanted: &[[u8; 32]]) -> Vec<Pointer> {
        let held = self.held.lock().expect("held");
        wanted
            .iter()
            .take(MAX_POINTERS)
            .filter_map(|signer| {
                let (signed, at) = held.get(signer)?;
                (at.elapsed() < KEEP).then(|| Pointer { signer: *signer, signed: signed.clone() })
            })
            .collect()
    }

    pub(crate) fn find(&self, keys: &[RecordKey], endpoint: &EndpointId) -> Option<EndpointAddr> {
        let held = self.held.lock().expect("held");
        keys.iter().find_map(|key| {
            let (signed, at) = held.get(&key.public())?;
            (at.elapsed() < KEEP).then(|| open_address(key, &signed.value, endpoint)).flatten()
        })
    }

    pub(crate) async fn wait(&self, keys: &[RecordKey], endpoint: &EndpointId) -> Option<EndpointAddr> {
        tokio::time::timeout(ASK_TIME, async {
            loop {
                let arrived = self.arrived.notified();
                tokio::pin!(arrived);
                arrived.as_mut().enable();
                if let Some(addr) = self.find(keys, endpoint) {
                    return addr;
                }
                arrived.await;
            }
        })
        .await
        .ok()
    }
}
