use std::sync::Arc;

use super::{Burrow, BurrowError, BurrowRoom};
use crate::lobby::{Change, Listing, Ticket, Watch};

#[derive(Clone, Debug, uniffi::Record)]
pub struct BurrowListing {
    pub id: String,
    pub places: u16,
    pub free: u16,
    pub payload: Vec<u8>,
    pub updated: u64,
    pub ticket: Vec<u8>,
}

impl From<Listing> for BurrowListing {
    fn from(listing: Listing) -> Self {
        Self {
            id: listing.id.to_z32(),
            places: listing.places,
            free: listing.free,
            payload: listing.payload,
            updated: listing.updated,
            ticket: listing.ticket.to_bytes(),
        }
    }
}

#[derive(Clone, Debug, uniffi::Enum)]
pub enum BurrowLobbyChange {
    Listed { listing: BurrowListing },
    Gone { id: String },
}

#[derive(uniffi::Object)]
pub struct BurrowLobbyWatch {
    watch: Arc<Watch>,
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowLobbyWatch {
    pub async fn next(&self) -> Option<BurrowLobbyChange> {
        Some(match self.watch.next().await? {
            Change::Listed(listing) => BurrowLobbyChange::Listed { listing: listing.into() },
            Change::Gone(id) => BurrowLobbyChange::Gone { id: id.to_z32() },
        })
    }

    pub fn close(&self) {
        self.watch.close();
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl Burrow {
    pub fn public_watch(&self, topic: Vec<u8>) -> Result<Arc<BurrowLobbyWatch>, BurrowError> {
        let _runtime = self.enter();
        Ok(Arc::new(BurrowLobbyWatch { watch: self.app.public_watch(&topic)? }))
    }

    pub async fn public_host(
        &self,
        topics: Vec<Vec<u8>>,
        places: u16,
        payload: Vec<u8>,
        name: String,
    ) -> Result<Arc<BurrowRoom>, BurrowError> {
        Ok(BurrowRoom::new(self.app.public_host(&topics, places, payload, name).await?))
    }

    pub async fn public_join(&self, listing: BurrowListing, name: String) -> Result<Arc<BurrowRoom>, BurrowError> {
        Ok(BurrowRoom::new(self.app.public_join(&Ticket::from_bytes(&listing.ticket)?, name).await?))
    }
}
