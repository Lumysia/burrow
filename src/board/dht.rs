use futures_lite::StreamExt;
use n0_mainline::{MutableItem, SigningKey};

use super::{Board, Found, Pending};
use crate::Error;

pub(crate) struct Dht {
    dht: n0_mainline::Dht,
}

impl Dht {
    pub(crate) fn start(bootstrap: &[String]) -> Result<Self, Error> {
        let dht =
            if bootstrap.is_empty() { n0_mainline::Dht::client()? } else { n0_mainline::Dht::builder().bootstrap(bootstrap).build()? };
        Ok(Self { dht })
    }
}

impl Board for Dht {
    fn put<'a>(&'a self, signer: &'a SigningKey, salt: Option<&'a [u8]>, seq: i64, value: &'a [u8]) -> Pending<'a, Result<(), Error>> {
        Box::pin(async move {
            let item = MutableItem::new(signer, value, seq, salt);
            self.dht.put_mutable(item, None).await.map_err(|e| Error::Publish(e.to_string()))?;
            Ok(())
        })
    }

    fn get<'a>(&'a self, signer: &'a [u8; 32], salt: Option<&'a [u8]>) -> Pending<'a, Vec<Found>> {
        Box::pin(async move {
            let Ok(mut items) = self.dht.get_mutable(signer, salt, None).await else { return Vec::new() };
            let mut found = Vec::new();
            while let Some(item) = items.next().await {
                found.push(Found { seq: item.seq(), value: item.value().to_vec() });
            }
            found
        })
    }
}
