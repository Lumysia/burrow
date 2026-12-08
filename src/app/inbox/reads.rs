use std::collections::BTreeMap;

use super::{Inbox, InboxEntry, Loaded, PAGE, decode, encode};
use crate::{
    Error,
    app::storage::{StorageKind, Store, keys},
};

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ReadMark {
    pub person: String,
    pub up_to: u64,
}

type Marks = BTreeMap<String, Vec<u8>>;

impl Loaded {
    async fn marks(&mut self, store: &Store, person: &str) -> Result<&mut Marks, Error> {
        if !self.reads.contains_key(person) {
            let key = keys::reads(person);
            let marks = decode(store.get(&key).await?, &key)?;
            self.reads.insert(person.to_string(), marks);
        }
        Ok(self.reads.get_mut(person).expect("loaded"))
    }
}

fn seq_of(all: &[InboxEntry], id: &[u8]) -> Option<u64> {
    all.iter().find(|e| e.id == id).map(|e| e.seq)
}

impl Inbox {
    pub async fn read_up_to(&self, person: &str, up_to: u64) -> Option<Vec<u8>> {
        let mut loaded = self.loaded.lock().await;
        let meta = loaded.index.get(person).copied()?;
        let read = up_to.saturating_add(1).min(meta.next);
        if read <= meta.read {
            return None;
        }
        let id = loaded.page(&self.store, person, (read - 1) / PAGE).await.ok()?.iter().rev().find(|e| e.seq < read).map(|e| e.id.clone());
        let meta = loaded.index.get_mut(person)?;
        meta.unread = meta.unread.saturating_sub(read - meta.read).min(meta.next - read);
        meta.read = read;
        self.store.later(keys::INBOX, encode(&loaded.index), StorageKind::State);
        id
    }

    pub async fn read_id(&self, person: &str) -> Result<Option<Vec<u8>>, Error> {
        let mut loaded = self.loaded.lock().await;
        let Some(meta) = loaded.index.get(person).copied() else { return Ok(None) };
        if meta.read <= meta.first {
            return Ok(None);
        }
        let last = meta.read - 1;
        Ok(loaded.page(&self.store, person, last / PAGE).await?.iter().rev().find(|e| e.seq <= last).map(|e| e.id.clone()))
    }

    pub async fn read_to_id(&self, person: &str, id: &[u8]) -> Result<Option<u64>, Error> {
        let mut loaded = self.loaded.lock().await;
        let all = self.all(&mut loaded, person).await?;
        let Some(seq) = seq_of(&all, id) else { return Ok(None) };
        let Some(meta) = loaded.index.get_mut(person) else { return Ok(None) };
        let read = seq + 1;
        if read <= meta.read {
            return Ok(None);
        }
        meta.unread = all.iter().filter(|e| e.seq >= read && !e.mine).count() as u64;
        meta.read = read;
        self.store.later(keys::INBOX, encode(&loaded.index), StorageKind::State);
        Ok(Some(seq))
    }

    pub async fn mark_read_by(&self, person: &str, reader: &str, id: Vec<u8>) -> Result<Option<u64>, Error> {
        let mut loaded = self.loaded.lock().await;
        let all = self.all(&mut loaded, person).await?;
        let new = seq_of(&all, &id);
        let marks = loaded.marks(&self.store, person).await?;
        let old = marks.get(reader).and_then(|old| seq_of(&all, old));
        if old.is_some() && (new.is_none() || new <= old) {
            return Ok(None);
        }
        marks.insert(reader.to_string(), id);
        self.store.later(&keys::reads(person), encode(&*marks), StorageKind::State);
        Ok(new)
    }

    pub async fn read_marks(&self, person: &str) -> Result<Vec<ReadMark>, Error> {
        let mut loaded = self.loaded.lock().await;
        let all = self.all(&mut loaded, person).await?;
        let marks = loaded.marks(&self.store, person).await?.clone();
        Ok(marks.into_iter().filter_map(|(person, id)| Some(ReadMark { person, up_to: seq_of(&all, &id)? })).collect())
    }

    pub async fn read_ids(&self) -> Result<Vec<(String, Vec<u8>)>, Error> {
        let people: Vec<String> = self.loaded.lock().await.index.keys().cloned().collect();
        let mut ids = Vec::new();
        for person in people {
            if let Some(id) = self.read_id(&person).await? {
                ids.push((person, id));
            }
        }
        Ok(ids)
    }
}
