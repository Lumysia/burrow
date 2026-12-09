use iroh_blobs::{
    Hash,
    api::remote::GetProgressItem,
    provider::events::{AbortReason, EventMask, EventSender, ProviderMessage, RequestMode},
};
use tokio::io::AsyncWrite;

use super::blobs::*;
use super::*;
use crate::{
    Attachment,
    attachments::{open_into, sealed_size},
};

impl Node {
    pub(super) async fn fetch_into<W>(
        &self,
        from: PersonId,
        attachment: &Attachment,
        writer: &mut W,
        progress: Option<Progress>,
    ) -> Result<(), Error>
    where
        W: AsyncWrite + Unpin,
    {
        let malformed = |_| Error::Stream("not an attachment".into());
        let (hash, key) = (attachment.hash().map_err(malformed)?, attachment.key().map_err(malformed)?);
        let total = sealed_size(attachment.size).ok_or_else(|| Error::Stream("not an attachment".into()))?;
        let blobs = &self.shared.blobs;
        if !blobs.complete(hash).await {
            blobs.got_once(hash).await?;
            if let Err(error) = self.fetch_blob(from, hash, total, progress.clone()).await {
                blobs.release_unless_resumable(hash, total).await;
                return Err(error);
            }
            self.shared.change(|circle| circle.access.allow(*hash.as_bytes(), from));
            blobs.keep_within_cap(Some(hash)).await?;
        } else if let Some(progress) = &progress {
            progress(total, total);
        }
        open_into(blobs.store().reader(hash), writer, &key, attachment.size, &|_| {})
            .await
            .map_err(|error| Error::Stream(format!("the attachment: {error}")))
    }

    pub(super) async fn fetch_blob(&self, from: PersonId, hash: Hash, total: u64, progress: Option<Progress>) -> Result<(), Error> {
        let mut sources: Vec<(EndpointId, PersonId)> = Vec::new();
        let mut people = vec![from];
        people.extend(self.person().filter(|me| *me != from));
        for person in &people {
            if let Some(list) = self.list_of(person) {
                sources.extend(list.devices().iter().map(|e| (e.device.endpoint, *person)).filter(|(e, _)| *e != self.id()));
            }
        }
        for (person, friend) in self.circle().friends().filter(|(p, _)| !people.contains(p)) {
            sources.extend(friend.list.devices().iter().map(|e| (e.device.endpoint, *person)));
        }
        for holder in self.shared.groups.holders(hash.as_bytes()) {
            if !sources.contains(&holder) {
                if people.contains(&holder.1) {
                    sources.insert(0, holder);
                } else {
                    sources.push(holder);
                }
            }
        }
        let mut live = Vec::new();
        for source in &sources {
            if self.cached(&source.0, Some(source.1)).await.is_some() {
                live.push(*source);
            }
        }
        let away: Vec<(EndpointId, PersonId)> = sources.iter().filter(|s| !live.contains(s) && people.contains(&s.1)).copied().collect();
        let mut fetched = Err(Error::Network("the sender is not reachable and no friend who holds it is either; try again later".into()));
        for (endpoint, person) in live {
            if self.fetch_from(endpoint, person, hash, total, progress.clone()).await.is_ok() {
                fetched = Ok(());
                break;
            }
        }
        if fetched.is_err() && !away.is_empty() {
            let dials = away.iter().map(|(endpoint, person)| Box::pin(self.dial_blobs(*endpoint, *person)));
            if let Ok(Ok((session, _))) = tokio::time::timeout(AWAY_DIAL, futures_util::future::select_ok(dials)).await {
                fetched = self.fetch_over(session, hash, total, progress.clone()).await;
            }
        }
        if fetched.is_ok() && !(self.shared.blobs.complete(hash).await && self.shared.blobs.size(hash).await == total) {
            fetched = Err(Error::Stream("the blob is not the size it was sent as".into()));
        }
        fetched
    }

    fn list_of(&self, person: &PersonId) -> Option<DeviceList> {
        match self.own_list().filter(|list| list.person() == *person) {
            Some(list) => Some(list),
            None => self.circle().friend(person).map(|f| f.list.clone()),
        }
    }

    pub(super) async fn fetch_from_sender(&self, from: PersonId, hash: Hash, total: u64) -> Result<(), Error> {
        self.fetch_from_any(from, hash, total, None).await?;
        if self.shared.blobs.complete(hash).await && self.shared.blobs.size(hash).await == total {
            Ok(())
        } else {
            Err(Error::Stream("the blob is not the size it was sent as".into()))
        }
    }

    async fn fetch_from_any(&self, from: PersonId, hash: Hash, total: u64, progress: Option<Progress>) -> Result<(), Error> {
        let own = self.own_list().filter(|list| list.person() == from);
        let list = match own {
            Some(list) => list,
            None => self.circle().friend(&from).map(|f| f.list.clone()).ok_or_else(|| Error::Stream("not a friend".into()))?,
        };
        let mut last = Error::Stream("no device of theirs has it".into());
        for entry in list.devices().iter().filter(|e| e.device.endpoint != self.id()) {
            match self.fetch_from(entry.device.endpoint, from, hash, total, progress.clone()).await {
                Ok(()) => return Ok(()),
                Err(error) => last = error,
            }
        }
        Err(last)
    }

    async fn fetch_from(
        &self,
        endpoint: EndpointId,
        person: PersonId,
        hash: Hash,
        total: u64,
        progress: Option<Progress>,
    ) -> Result<(), Error> {
        let session = self.dial_blobs(endpoint, person).await?;
        self.fetch_over(session, hash, total, progress).await
    }

    async fn dial_blobs(&self, endpoint: EndpointId, person: PersonId) -> Result<Session, Error> {
        let session = self.dial(endpoint.into(), Purpose::Blobs).await?;
        if session.peer().person() != Some(person) {
            session.close(0, b"not who was asked for");
            return Err(Error::Handshake("the device belongs to someone else".into()));
        }
        Ok(session)
    }

    async fn fetch_over(&self, session: Session, hash: Hash, total: u64, progress: Option<Progress>) -> Result<(), Error> {
        let had = self.shared.blobs.arrived(hash).await;
        let mut items = std::pin::pin!(self.shared.blobs.store().remote().fetch(session.connection().clone(), hash).stream());
        let mut result = Err(Error::Stream("the transfer stopped".into()));
        while let Some(item) = items.next().await {
            match item {
                GetProgressItem::Progress(done) => {
                    let done = had + done;
                    if done > total {
                        result = Err(Error::Stream("the blob is larger than it was sent as".into()));
                        break;
                    }
                    if let Some(progress) = &progress {
                        progress(done.min(total), total);
                    }
                }
                GetProgressItem::Done(_) => {
                    result = Ok(());
                    break;
                }
                GetProgressItem::Error(error) => {
                    result = Err(blob_error(error));
                    break;
                }
            }
        }
        session.close(0, b"done");
        result
    }
}

pub(super) async fn provide(session: Session, shared: Arc<Shared>) {
    let Some(asker) = session.peer().person() else { return };
    let session = Arc::new(session);
    shared.serve(&session, session.peer().clone());
    let peer = session.peer().clone();
    let mask = EventMask { get: RequestMode::Intercept, get_many: RequestMode::Disabled, ..EventMask::DEFAULT };
    let (events, mut requests) = EventSender::channel(16, mask);
    let checking = shared.clone();
    let deciding = tokio::spawn(async move {
        while let Some(request) = requests.recv().await {
            if let ProviderMessage::GetRequestReceived(request) = request {
                let hash = *request.inner.request.hash.as_bytes();
                let allowed = checking.own_device(&peer)
                    || (checking.member(&peer) && checking.circle.read().expect("circle").access.allowed(&hash, &asker))
                    || checking.groups.serves(&peer.device.endpoint, &hash);
                let _ = request.tx.send(if allowed { Ok(()) } else { Err(AbortReason::Permission) }).await;
            }
        }
    });
    let store = shared.blobs.store().clone();
    iroh_blobs::provider::handle_connection(session.connection().clone(), store, events).await;
    deciding.abort();
    drop(session);
}
