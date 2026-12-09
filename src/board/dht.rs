use futures_lite::StreamExt;
use n0_mainline::{MutableItem, SigningKey};

use super::{Board, Found, Pending, Slot};
use crate::Error;

pub(crate) struct Dht {
    dht: n0_mainline::Dht,
}

impl Dht {
    pub(crate) fn start(bootstrap: &[String]) -> Result<Self, Error> {
        Ok(Self { dht: mainline(bootstrap)? })
    }
}

pub(crate) fn mainline(bootstrap: &[String]) -> Result<n0_mainline::Dht, Error> {
    Ok(if bootstrap.is_empty() { n0_mainline::Dht::client()? } else { n0_mainline::Dht::builder().bootstrap(bootstrap).build()? })
}

impl Board for Dht {
    fn put<'a>(&'a self, slot: &'a Slot<'a>, key: &'a SigningKey, seq: i64, value: &'a [u8]) -> Pending<'a, Result<(), Error>> {
        Box::pin(async move {
            let item = MutableItem::new(key, value, seq, slot.salt);
            self.dht.put_mutable(item, None).await.map_err(|e| Error::Network(e.to_string()))?;
            Ok(())
        })
    }

    fn probe(&self) -> Pending<'_, Vec<super::Probe>> {
        Box::pin(async move {
            let started = std::time::Instant::now();
            let nodes = self.dht.info().await.map(|info| info.routing_table_size()).unwrap_or(0);
            let ms = started.elapsed().as_millis() as u64;
            vec![super::Probe { target: "mainline dht".into(), reached: nodes > 0, ms, note: format!("{nodes} nodes known") }]
        })
    }

    fn get<'a>(&'a self, slot: &'a Slot<'a>) -> Pending<'a, Vec<Found>> {
        Box::pin(async move {
            let Ok(mut items) = self.dht.get_mutable(&slot.signer, slot.salt, None).await else { return Vec::new() };
            let mut found = Vec::new();
            while let Some(item) = items.next().await {
                found.push(Found { seq: item.seq(), value: item.value().to_vec() });
            }
            found
        })
    }
}
