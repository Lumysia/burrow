use std::{
    collections::HashMap,
    io::{self, Write},
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};

use crate::Error;

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum StorageKind {
    Secret,
    State,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum StorageError {
    #[error("{reason}")]
    Failed { reason: String },
}

impl From<uniffi::UnexpectedUniFFICallbackError> for StorageError {
    fn from(error: uniffi::UnexpectedUniFFICallbackError) -> Self {
        Self::Failed { reason: error.reason }
    }
}

impl From<StorageError> for Error {
    fn from(error: StorageError) -> Self {
        Error::Storage(format!("storage: {error}"))
    }
}

#[uniffi::export(with_foreign)]
pub trait BurrowStorage: Send + Sync {
    fn get(&self, key: String) -> Result<Option<Vec<u8>>, StorageError>;
    fn put(&self, key: String, value: Vec<u8>, kind: StorageKind) -> Result<(), StorageError>;
    fn delete(&self, key: String) -> Result<(), StorageError>;
}

pub(crate) mod keys {
    pub const DEVICE: &str = "v1/device";
    pub const ROOT: &str = "v1/root";
    pub const STATE: &str = "v1/state";
    pub const PROFILES: &str = "v1/profiles";
    pub const ROOM: &str = "v1/room";
    pub const INBOX: &str = "v1/inbox/index";
    pub const GROUP_KEYS: &str = "v1/groups/keys";
    pub const GROUP_BUNDLES: &str = "v1/groups/bundles";
    pub const GROUP_INDEX: &str = "v1/groups/index";
    pub const MOMENT_INDEX: &str = "v1/moments/index";

    pub fn moment(id: &str) -> String {
        format!("v1/moments/{id}")
    }

    pub fn group(id: &str) -> String {
        format!("v1/groups/{id}")
    }

    pub fn picture(hash: &[u8]) -> String {
        format!("v1/pictures/{}", data_encoding::HEXLOWER.encode(hash))
    }

    pub fn page(conversation: &str, page: u64) -> String {
        format!("v1/inbox/{conversation}/{page}")
    }

    pub fn seen(conversation: &str) -> String {
        format!("v1/inbox/{conversation}/seen")
    }
}

pub struct FolderStorage {
    root: PathBuf,
}

impl FolderStorage {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    fn path(&self, key: &str) -> Result<PathBuf, StorageError> {
        let fine = !key.is_empty()
            && key.split('/').all(|part| {
                !part.is_empty() && part != "." && part != ".." && part.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
            });
        if !fine {
            return Err(StorageError::Failed { reason: format!("not a storage key: {key}") });
        }
        Ok(self.root.join(key))
    }

    fn write(&self, key: &str, value: &[u8]) -> io::Result<()> {
        let path = self.path(key).map_err(io::Error::other)?;
        let dir = path.parent().expect("a key has a folder");
        let mut builder = std::fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(dir)?;
        let name = path.file_name().expect("a key has a name").to_string_lossy();
        let partial = dir.join(format!(".{name}.part"));
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        let mut file = options.open(&partial)?;
        file.write_all(value)?;
        file.sync_all()?;
        std::fs::rename(&partial, &path)?;
        std::fs::File::open(dir)?.sync_all()
    }
}

fn failed(key: &str, error: io::Error) -> StorageError {
    StorageError::Failed { reason: format!("{key}: {error}") }
}

impl BurrowStorage for FolderStorage {
    fn get(&self, key: String) -> Result<Option<Vec<u8>>, StorageError> {
        match std::fs::read(self.path(&key)?) {
            Ok(bytes) => Ok(Some(bytes)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(failed(&key, error)),
        }
    }

    fn put(&self, key: String, value: Vec<u8>, _kind: StorageKind) -> Result<(), StorageError> {
        self.write(&key, &value).map_err(|e| failed(&key, e))
    }

    fn delete(&self, key: String) -> Result<(), StorageError> {
        match std::fs::remove_file(self.path(&key)?) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => Err(failed(&key, error)),
            _ => Ok(()),
        }
    }
}

#[derive(Default)]
pub struct MemoryStorage {
    values: Mutex<HashMap<String, (Vec<u8>, StorageKind)>>,
    puts: std::sync::atomic::AtomicU64,
}

impl MemoryStorage {
    pub fn puts(&self) -> u64 {
        self.puts.load(std::sync::atomic::Ordering::Relaxed)
    }

    pub fn kind(&self, key: &str) -> Option<StorageKind> {
        self.values.lock().expect("values").get(key).map(|(_, kind)| *kind)
    }

    pub fn keys(&self) -> Vec<String> {
        let mut keys: Vec<String> = self.values.lock().expect("values").keys().cloned().collect();
        keys.sort();
        keys
    }
}

impl BurrowStorage for MemoryStorage {
    fn get(&self, key: String) -> Result<Option<Vec<u8>>, StorageError> {
        Ok(self.values.lock().expect("values").get(&key).map(|(value, _)| value.clone()))
    }

    fn put(&self, key: String, value: Vec<u8>, kind: StorageKind) -> Result<(), StorageError> {
        self.puts.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        self.values.lock().expect("values").insert(key, (value, kind));
        Ok(())
    }

    fn delete(&self, key: String) -> Result<(), StorageError> {
        self.values.lock().expect("values").remove(&key);
        Ok(())
    }
}

pub(crate) const SETTLE: Duration = Duration::from_millis(250);
const RETRY: Duration = Duration::from_secs(5);

#[derive(Clone)]
enum Change {
    Put(Vec<u8>, StorageKind),
    Delete,
}

#[derive(Default)]
struct Pending {
    changes: HashMap<String, Change>,
    written: HashMap<String, blake3::Hash>,
}

pub(crate) struct Store {
    storage: Arc<dyn BurrowStorage>,
    pending: Mutex<Pending>,
    flushing: tokio::sync::Mutex<()>,
    wake: tokio::sync::Notify,
}

impl Store {
    pub fn new(storage: Arc<dyn BurrowStorage>) -> Arc<Self> {
        Arc::new(Self { storage, pending: Mutex::default(), flushing: tokio::sync::Mutex::new(()), wake: tokio::sync::Notify::new() })
    }

    pub async fn get(&self, key: &str) -> Result<Option<Vec<u8>>, Error> {
        if let Some(change) = self.pending.lock().expect("pending").changes.get(key) {
            return Ok(match change {
                Change::Put(value, _) => Some(value.clone()),
                Change::Delete => None,
            });
        }
        let (storage, key) = (self.storage.clone(), key.to_string());
        Ok(tokio::task::spawn_blocking(move || storage.get(key)).await.map_err(|e| Error::Storage(e.to_string()))??)
    }

    pub fn later(&self, key: &str, value: Vec<u8>, kind: StorageKind) {
        let mut pending = self.pending.lock().expect("pending");
        if pending.written.get(key) == Some(&blake3::hash(&value)) {
            pending.changes.remove(key);
            return;
        }
        pending.changes.insert(key.to_string(), Change::Put(value, kind));
        drop(pending);
        self.wake.notify_one();
    }

    pub fn later_delete(&self, key: &str) {
        self.pending.lock().expect("pending").changes.insert(key.to_string(), Change::Delete);
        self.wake.notify_one();
    }

    pub async fn now(&self, key: &str, value: Vec<u8>, kind: StorageKind) -> Result<(), Error> {
        self.pending.lock().expect("pending").changes.insert(key.to_string(), Change::Put(value, kind));
        self.flush().await
    }

    pub async fn delete(&self, key: &str) -> Result<(), Error> {
        self.pending.lock().expect("pending").changes.insert(key.to_string(), Change::Delete);
        self.flush().await
    }

    pub async fn flush(&self) -> Result<(), Error> {
        let _flushing = self.flushing.lock().await;
        let changes: Vec<(String, Change)> = self.pending.lock().expect("pending").changes.drain().collect();
        let mut first_error = None;
        for (key, change) in changes {
            let hash = match &change {
                Change::Put(value, _) => Some(blake3::hash(value)),
                Change::Delete => None,
            };
            if hash.is_some() && self.pending.lock().expect("pending").written.get(&key) == hash.as_ref() {
                continue;
            }
            let (storage, target, attempt) = (self.storage.clone(), key.clone(), change.clone());
            let done = tokio::task::spawn_blocking(move || match attempt {
                Change::Put(value, kind) => storage.put(target, value, kind),
                Change::Delete => storage.delete(target),
            })
            .await
            .map_err(|e| Error::Storage(e.to_string()))
            .and_then(|done| done.map_err(Error::from));
            let mut pending = self.pending.lock().expect("pending");
            match (done, hash) {
                (Ok(()), Some(hash)) => {
                    pending.written.insert(key, hash);
                }
                (Ok(()), None) => {
                    pending.written.remove(&key);
                }
                (Err(error), _) => {
                    pending.written.remove(&key);
                    pending.changes.entry(key).or_insert(change);
                    first_error.get_or_insert(error);
                }
            }
        }
        first_error.map_or(Ok(()), Err)
    }

    pub async fn settle(self: Arc<Self>, report: impl Fn(Error)) {
        loop {
            self.wake.notified().await;
            tokio::time::sleep(SETTLE).await;
            if let Err(error) = self.flush().await {
                report(error);
                tokio::time::sleep(RETRY).await;
                self.wake.notify_one();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_burst_of_changes_is_written_once_and_an_unchanged_value_not_again() {
        let memory = Arc::new(MemoryStorage::default());
        let store = Store::new(memory.clone());
        for i in 0..10u8 {
            store.later("v1/state", vec![i], StorageKind::State);
        }
        store.flush().await.unwrap();
        assert_eq!((memory.puts(), memory.get("v1/state".into()).unwrap()), (1, Some(vec![9])));
        store.later("v1/state", vec![9], StorageKind::State);
        store.now("v1/state", vec![9], StorageKind::State).await.unwrap();
        assert_eq!(memory.puts(), 1);
        store.later("v1/state", vec![1], StorageKind::State);
        store.later("v1/state", vec![9], StorageKind::State);
        store.flush().await.unwrap();
        assert_eq!(memory.puts(), 1);
    }

    #[test]
    fn a_folder_refuses_keys_that_leave_it() {
        let folder = FolderStorage::new(std::env::temp_dir().join("burrow-keys-test"));
        assert!(folder.get("../outside".into()).is_err());
        assert!(folder.get("v1//state".into()).is_err());
        assert!(folder.get("v1/state".into()).is_ok());
    }
}
