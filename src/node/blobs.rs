use std::path::Path;

use iroh_blobs::{
    Hash,
    api::Store,
    provider::events::EventSender,
    store::{fs::FsStore, mem::MemStore},
};

use super::*;
use crate::{Attachment, attachments};

pub(super) enum Blobs {
    Memory(MemStore),
    Files(FsStore),
}

fn blob_error(error: impl std::fmt::Display) -> Error {
    Error::Stream(format!("the blob store: {error}"))
}

impl Blobs {
    pub(super) async fn open(dir: Option<&Path>) -> Result<Self, Error> {
        match dir {
            None => Ok(Self::Memory(MemStore::new())),
            Some(dir) => FsStore::load(dir.join("blobs")).await.map(Self::Files).map_err(blob_error),
        }
    }

    pub(super) fn store(&self) -> &Store {
        match self {
            Self::Memory(store) => store,
            Self::Files(store) => store,
        }
    }
}

impl Node {
    pub async fn attach(&self, bytes: &[u8], name: String, mime: String) -> Result<Attachment, Error> {
        let (key, sealed) = attachments::seal(bytes).map_err(|_| Error::Stream("an attachment that large is not sent".into()))?;
        let tag = self.shared.blobs.store().add_bytes(sealed).await.map_err(blob_error)?;
        Ok(Attachment { hash: tag.hash.as_bytes().to_vec(), key: key.to_vec(), size: bytes.len() as u64, name, mime })
    }

    pub async fn fetch_attachment(&self, from: PersonId, attachment: &Attachment) -> Result<Vec<u8>, Error> {
        let malformed = |_| Error::Stream("not an attachment".into());
        let (hash, key) = (attachment.hash().map_err(malformed)?, attachment.key().map_err(malformed)?);
        let store = self.shared.blobs.store();
        if !store.remote().local(hash).await.is_ok_and(|info| info.is_complete()) {
            self.fetch_from_any(from, hash).await?;
        }
        let sealed = store.get_bytes(hash).await.map_err(blob_error)?;
        let bytes = attachments::open(&key, &sealed).map_err(|_| Error::Stream("the attachment does not open".into()))?;
        if bytes.len() as u64 != attachment.size {
            return Err(Error::Stream("the attachment is not the size it was sent as".into()));
        }
        Ok(bytes)
    }

    async fn fetch_from_any(&self, from: PersonId, hash: Hash) -> Result<(), Error> {
        let own = self.own_list().filter(|list| list.person() == from);
        let list = match own {
            Some(list) => list,
            None => self.circle().friend(&from).map(|f| f.list.clone()).ok_or_else(|| Error::Stream("not a friend".into()))?,
        };
        let mut last = Error::Stream("no device of theirs has it".into());
        for entry in list.devices().iter().filter(|e| e.device.endpoint != self.id()) {
            match self.fetch_from(entry.device.endpoint, from, hash).await {
                Ok(()) => return Ok(()),
                Err(error) => last = error,
            }
        }
        Err(last)
    }

    async fn fetch_from(&self, endpoint: EndpointId, person: PersonId, hash: Hash) -> Result<(), Error> {
        let session = self.dial(endpoint.into(), Purpose::Blobs).await?;
        if session.peer().person() != Some(person) {
            session.close(0, b"not who was asked for");
            return Err(Error::Handshake("the device belongs to someone else".into()));
        }
        let fetched = self.shared.blobs.store().remote().fetch(session.connection().clone(), hash).await;
        session.close(0, b"done");
        fetched.map(|_| ()).map_err(blob_error)
    }
}

pub(super) async fn provide(session: Session, shared: Arc<Shared>) {
    let store = shared.blobs.store().clone();
    iroh_blobs::provider::handle_connection(session.connection().clone(), store, EventSender::DEFAULT).await;
    drop(session);
}
