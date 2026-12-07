use std::{
    collections::HashMap,
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

use iroh_blobs::{
    Hash,
    api::{Store, blobs::BlobStatus, remote::GetProgressItem, tags::TagInfo},
    provider::events::{AbortReason, EventMask, EventSender, ProviderMessage, RequestMode},
    store::{
        GcConfig,
        fs::{FsStore, options::Options as FsOptions},
        mem::{MemStore, Options as MemOptions},
    },
};
use tokio::io::{AsyncRead, AsyncWrite};

use super::*;
use crate::{
    Attachment,
    attachments::{open_into, seal_stream, sealed_size},
    suite::random,
};

pub type Progress = Arc<dyn Fn(u64, u64) + Send + Sync>;

const SWEEP: Duration = Duration::from_secs(60);
const AWAY_DIAL: Duration = Duration::from_secs(10);
pub const DEFAULT_STORAGE: u64 = 2 * 1024 * 1024 * 1024;
pub const MAX_IN_MEMORY: u64 = 64 * 1024 * 1024;

const AUTOMATIC_FETCHES: usize = 4;

pub(super) struct Blobs {
    store: Kept,
    pub(super) cap: AtomicU64,
    reserved: Arc<AtomicU64>,
    admitting: tokio::sync::Mutex<()>,
    fetching: Arc<tokio::sync::Semaphore>,
}

pub(super) struct Reservation {
    size: u64,
    reserved: Arc<AtomicU64>,
    _permit: tokio::sync::OwnedSemaphorePermit,
}

impl Drop for Reservation {
    fn drop(&mut self) {
        self.reserved.fetch_sub(self.size, Ordering::Relaxed);
    }
}

enum Kept {
    Memory(MemStore),
    Files(FsStore),
}

fn blob_error(error: impl std::fmt::Display) -> Error {
    Error::Stream(format!("the blob store: {error}"))
}

fn mine(hash: &Hash) -> String {
    format!("mine/{}", hash.to_hex())
}

fn got(at: u64, hash: &Hash) -> String {
    format!("got/{at:016x}/{}", hash.to_hex())
}

fn seed(expires: u64, hash: &Hash) -> String {
    format!("seed/{expires:016x}/{}", hash.to_hex())
}

fn seed_expiry(name: &[u8]) -> Option<u64> {
    let rest = name.strip_prefix(b"seed/")?;
    u64::from_str_radix(std::str::from_utf8(rest.get(..16)?).ok()?, 16).ok()
}

impl Blobs {
    pub(super) async fn open(dir: Option<&Path>, cap: Option<u64>) -> Result<Self, Error> {
        let gc = || Some(GcConfig { interval: SWEEP, add_protected: None });
        let store = match dir {
            None => Kept::Memory(MemStore::new_with_opts(MemOptions { gc_config: gc() })),
            Some(dir) => {
                let root = dir.join("blobs");
                let mut options = FsOptions::new(&root);
                options.gc = gc();
                Kept::Files(FsStore::load_with_opts(root.join("blobs.db"), options).await.map_err(blob_error)?)
            }
        };
        Ok(Self {
            store,
            cap: AtomicU64::new(cap.unwrap_or(DEFAULT_STORAGE)),
            reserved: Arc::default(),
            admitting: tokio::sync::Mutex::new(()),
            fetching: Arc::new(tokio::sync::Semaphore::new(AUTOMATIC_FETCHES)),
        })
    }

    pub(super) fn store(&self) -> &Store {
        match &self.store {
            Kept::Memory(store) => store,
            Kept::Files(store) => store,
        }
    }

    pub(super) async fn size(&self, hash: Hash) -> u64 {
        match self.store().status(hash).await {
            Ok(BlobStatus::Complete { size }) => size,
            Ok(BlobStatus::Partial { size: Some(size) }) => size,
            Ok(BlobStatus::Partial { size: None }) => self.arrived(hash).await,
            _ => 0,
        }
    }

    async fn arrived(&self, hash: Hash) -> u64 {
        self.store().remote().local(hash).await.map(|local| local.local_bytes()).unwrap_or(0)
    }

    pub(super) async fn complete(&self, hash: Hash) -> bool {
        matches!(self.store().status(hash).await, Ok(BlobStatus::Complete { .. }))
    }

    async fn held(&self) -> Result<(Vec<TagInfo>, HashMap<Hash, usize>, u64), Error> {
        let tags: Vec<TagInfo> = self.store().tags().list().await.map_err(blob_error)?.try_collect().await.map_err(blob_error)?;
        let mut held: HashMap<Hash, usize> = HashMap::new();
        for tag in &tags {
            *held.entry(tag.hash).or_default() += 1;
        }
        let mut total = 0;
        for hash in held.keys() {
            total += self.size(*hash).await;
        }
        Ok((tags, held, total))
    }

    pub(super) async fn reserve(&self, size: u64) -> Result<Reservation, Error> {
        let permit = self.fetching.clone().acquire_owned().await.map_err(|_| Error::Stream("closing".into()))?;
        let _admitting = self.admitting.lock().await;
        let cap = self.cap.load(Ordering::Relaxed);
        if cap != 0 {
            if size > cap {
                return Err(Error::Stream("larger than the storage kept for attachments".into()));
            }
            let room = self.reserved.load(Ordering::Relaxed).saturating_add(size);
            self.keep_within(cap.saturating_sub(room), None).await?;
            let (_, _, used) = self.held().await?;
            if used.saturating_add(room) > cap {
                return Err(Error::Stream("no room left for attachments".into()));
            }
        }
        self.reserved.fetch_add(size, Ordering::Relaxed);
        Ok(Reservation { size, reserved: self.reserved.clone(), _permit: permit })
    }

    pub(super) async fn keep_within_cap(&self, spare: Option<Hash>) -> Result<(), Error> {
        let cap = self.cap.load(Ordering::Relaxed);
        if cap == 0 {
            return Ok(());
        }
        self.keep_within(cap.saturating_sub(self.reserved.load(Ordering::Relaxed)), spare).await
    }

    async fn keep_within(&self, cap: u64, spare: Option<Hash>) -> Result<(), Error> {
        let (tags, mut held, mut total) = self.held().await?;
        let seeds = tags.iter().filter(|t| t.name.as_ref().starts_with(b"seed/"));
        for tag in seeds.chain(tags.iter().filter(|t| t.name.as_ref().starts_with(b"got/"))) {
            if total <= cap {
                break;
            }
            if Some(tag.hash) == spare {
                continue;
            }
            self.store().tags().delete(&tag.name).await.map_err(blob_error)?;
            let count = held.entry(tag.hash).or_default();
            *count = count.saturating_sub(1);
            if *count == 0 {
                total = total.saturating_sub(self.size(tag.hash).await);
            }
        }
        Ok(())
    }
}

impl Blobs {
    async fn got_once(&self, hash: Hash) -> Result<(), Error> {
        let tags: Vec<TagInfo> =
            self.store().tags().list_prefix(b"got/").await.map_err(blob_error)?.try_collect().await.map_err(blob_error)?;
        if tags.iter().any(|t| t.hash == hash) {
            return Ok(());
        }
        self.store().tags().set(got(now(), &hash), hash).await.map_err(blob_error)
    }

    pub(super) async fn tagged(&self) -> Result<std::collections::BTreeSet<[u8; 32]>, Error> {
        let tags: Vec<TagInfo> = self.store().tags().list().await.map_err(blob_error)?.try_collect().await.map_err(blob_error)?;
        Ok(tags.into_iter().map(|t| *t.hash.as_bytes()).collect())
    }

    pub(super) async fn release(&self, hash: Hash) -> Result<(), Error> {
        let tags: Vec<TagInfo> = self.store().tags().list().await.map_err(blob_error)?.try_collect().await.map_err(blob_error)?;
        for tag in tags.into_iter().filter(|t| t.hash == hash && !t.name.as_ref().starts_with(b"mine/")) {
            self.store().tags().delete(&tag.name).await.map_err(blob_error)?;
        }
        Ok(())
    }

    async fn release_unless_resumable(&self, hash: Hash, total: u64) {
        let arrived = self.arrived(hash).await;
        let honest = match self.store().status(hash).await {
            Ok(BlobStatus::Partial { size: Some(size) }) => size == total,
            Ok(BlobStatus::Partial { size: None }) => true,
            _ => false,
        };
        if !(honest && arrived > 0 && arrived <= total) {
            let _ = self.release(hash).await;
        }
    }

    pub(super) async fn keep_seed(&self, hash: Hash, expires: u64) -> Result<(), Error> {
        self.store().tags().set(seed(expires, &hash), hash).await.map_err(blob_error)
    }

    pub(super) async fn prune_seeds(&self, held: &std::collections::BTreeSet<[u8; 32]>, now: u64) -> Result<(), Error> {
        let tags: Vec<TagInfo> =
            self.store().tags().list_prefix(b"seed/").await.map_err(blob_error)?.try_collect().await.map_err(blob_error)?;
        for tag in tags {
            let expired = seed_expiry(tag.name.as_ref()).is_none_or(|expires| expires <= now);
            if expired || !held.contains(tag.hash.as_bytes()) {
                self.store().tags().delete(&tag.name).await.map_err(blob_error)?;
            }
        }
        Ok(())
    }
}

impl Node {
    pub async fn attach(&self, bytes: Vec<u8>, name: String, mime: String) -> Result<Attachment, Error> {
        let size = bytes.len() as u64;
        let mime = crate::guess_mime(&mime, &bytes[..bytes.len().min(crate::attachments::SNIFF)], &name);
        self.attach_from(std::io::Cursor::new(bytes), size, name, mime, None).await
    }

    pub async fn attach_file(&self, path: &Path, name: String, mime: String, progress: Option<Progress>) -> Result<Attachment, Error> {
        let mut head = vec![0; crate::attachments::SNIFF];
        let read = tokio::io::AsyncReadExt::read(&mut tokio::fs::File::open(path).await?, &mut head).await?;
        let mime = crate::guess_mime(&mime, &head[..read], &name);
        let file = tokio::fs::File::open(path).await?;
        let size = file.metadata().await?.len();
        self.attach_from(file, size, name, mime, progress).await
    }

    async fn attach_from<R>(
        &self,
        reader: R,
        size: u64,
        name: String,
        mime: String,
        progress: Option<Progress>,
    ) -> Result<Attachment, Error>
    where
        R: AsyncRead + Unpin + Send + 'static,
    {
        let key = random::<32>();
        let total = sealed_size(size).ok_or_else(|| Error::Stream("an attachment that large is not sent".into()))?;
        let mut done = 0;
        let stream = seal_stream(reader, size, key).inspect(move |part| {
            if let (Ok(part), Some(progress)) = (part, &progress) {
                done += part.len() as u64;
                progress(done, total);
            }
        });
        let store = self.shared.blobs.store();
        let temp = store.add_stream(stream).await.temp_tag().await.map_err(blob_error)?;
        let hash = temp.hash();
        store.tags().set(mine(&hash), hash).await.map_err(blob_error)?;
        drop(temp);
        self.shared.blobs.keep_within_cap(Some(hash)).await?;
        Ok(Attachment { hash: hash.as_bytes().to_vec(), key: key.to_vec(), size, name, mime })
    }

    pub async fn fetch_attachment(&self, from: PersonId, attachment: &Attachment) -> Result<Vec<u8>, Error> {
        if attachment.size > MAX_IN_MEMORY {
            return Err(Error::Stream("an attachment that large is fetched to a file".into()));
        }
        let mut bytes = Vec::new();
        self.fetch_into(from, attachment, &mut bytes, None).await?;
        Ok(bytes)
    }

    pub async fn fetch_attachment_to(
        &self,
        from: PersonId,
        attachment: &Attachment,
        path: &Path,
        progress: Option<Progress>,
    ) -> Result<(), Error> {
        let mut partial = path.as_os_str().to_owned();
        partial.push(".part");
        let mut file = tokio::fs::File::create(&partial).await?;
        if let Err(error) = self.fetch_into(from, attachment, &mut file, progress).await {
            drop(file);
            let _ = tokio::fs::remove_file(&partial).await;
            return Err(error);
        }
        drop(file);
        tokio::fs::rename(&partial, path).await?;
        Ok(())
    }

    pub async fn prefetch_attachment(&self, from: PersonId, attachment: &Attachment) -> Result<(), Error> {
        let hash = attachment.hash().map_err(|_| Error::Stream("not an attachment".into()))?;
        let blobs = &self.shared.blobs;
        if blobs.complete(hash).await {
            return Ok(());
        }
        let total = sealed_size(attachment.size).ok_or_else(|| Error::Stream("not an attachment".into()))?;
        let reservation = blobs.reserve(total).await?;
        blobs.got_once(hash).await?;
        let fetched = self.fetch_blob(from, hash, total, None).await;
        drop(reservation);
        blobs.keep_within_cap(Some(hash)).await?;
        match &fetched {
            Ok(()) => self.shared.change(|circle| circle.access.allow(*hash.as_bytes(), from)),
            Err(_) => blobs.release_unless_resumable(hash, total).await,
        }
        fetched
    }

    pub async fn forget_attachment(&self, attachment: &Attachment) -> Result<(), Error> {
        let hash = attachment.hash().map_err(|_| Error::Stream("not an attachment".into()))?;
        let tags = self.shared.blobs.store().tags();
        let named: Vec<_> = tags.list().await.map_err(blob_error)?.try_collect().await.map_err(blob_error)?;
        for tag in named.into_iter().filter(|t| t.hash == hash) {
            tags.delete(&tag.name).await.map_err(blob_error)?;
        }
        Ok(())
    }

    pub fn storage_cap(&self) -> u64 {
        self.shared.blobs.cap.load(Ordering::Relaxed)
    }

    pub async fn storage_used(&self) -> Result<u64, Error> {
        Ok(self.shared.blobs.held().await?.2)
    }

    pub async fn set_storage_cap(&self, cap: Option<u64>) -> Result<(), Error> {
        self.shared.blobs.cap.store(cap.unwrap_or(DEFAULT_STORAGE), Ordering::Relaxed);
        self.shared.blobs.keep_within_cap(None).await
    }

    async fn fetch_into<W>(&self, from: PersonId, attachment: &Attachment, writer: &mut W, progress: Option<Progress>) -> Result<(), Error>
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
        let mut fetched = Err(Error::Stream("the sender is not reachable and no friend who holds it is either; try again later".into()));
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
