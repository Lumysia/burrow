use std::{
    collections::{BTreeMap, HashMap, VecDeque},
    sync::Arc,
};

use serde::{Deserialize, Serialize};

use super::storage::{StorageKind, Store, keys};
use crate::{Attachment, Error};

const PAGE: u64 = 64;
const SEEN: usize = 4096;
const DAY: u64 = 24 * 60 * 60;
const CACHED_PAGES: usize = 256;
const DELIVERY_PAGES: usize = 4;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum InboxEntryKind {
    Direct,
    Letter,
    Group,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct InboxEntry {
    pub seq: u64,
    pub id: Vec<u8>,
    pub kind: InboxEntryKind,
    pub author: String,
    pub mine: bool,
    pub sent: u64,
    pub received: u64,
    pub text: String,
    pub reply_to: Option<Vec<u8>>,
    pub attachments: Vec<Attachment>,
    pub delivered: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct Conversation {
    pub person: String,
    pub count: u64,
    pub unread: u64,
    pub last: Option<InboxEntry>,
    pub muted: bool,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Retention {
    pub days: Option<u32>,
    pub per_conversation: Option<u64>,
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize)]
struct Meta {
    first: u64,
    next: u64,
    read: u64,
    unread: u64,
}

pub(crate) struct Incoming {
    pub person: String,
    pub entry: InboxEntry,
}

#[derive(Default)]
struct Loaded {
    index: BTreeMap<String, Meta>,
    pages: HashMap<(String, u64), Vec<InboxEntry>>,
    seen: HashMap<String, VecDeque<Vec<u8>>>,
}

pub(crate) struct Inbox {
    store: Arc<Store>,
    retention: Retention,
    loaded: tokio::sync::Mutex<Loaded>,
}

fn decode<T: serde::de::DeserializeOwned + Default>(bytes: Option<Vec<u8>>, key: &str) -> Result<T, Error> {
    match bytes {
        None => Ok(T::default()),
        Some(bytes) => crate::strict(&bytes).ok_or_else(|| Error::Storage(format!("{key} does not read"))),
    }
}

fn encode<T: Serialize>(value: &T) -> Vec<u8> {
    postcard::to_stdvec(value).expect("an inbox part encodes")
}

pub(crate) fn letter_id(from: &str, sent: u64, body: &[u8]) -> Vec<u8> {
    let mut hasher = blake3::Hasher::new_derive_key("burrow letter id");
    hasher.update(from.as_bytes());
    hasher.update(&sent.to_le_bytes());
    hasher.update(body);
    hasher.finalize().as_bytes()[..16].to_vec()
}

impl Loaded {
    fn trim(&mut self) {
        if self.pages.len() > CACHED_PAGES {
            self.pages.clear();
        }
    }

    async fn page(&mut self, store: &Store, person: &str, page: u64) -> Result<&mut Vec<InboxEntry>, Error> {
        let slot = (person.to_string(), page);
        if !self.pages.contains_key(&slot) {
            let key = keys::page(person, page);
            let entries = decode(store.get(&key).await?, &key)?;
            self.pages.insert(slot.clone(), entries);
        }
        Ok(self.pages.get_mut(&slot).expect("loaded"))
    }

    async fn seen(&mut self, store: &Store, person: &str) -> Result<&mut VecDeque<Vec<u8>>, Error> {
        if !self.seen.contains_key(person) {
            let key = keys::seen(person);
            let seen = decode(store.get(&key).await?, &key)?;
            self.seen.insert(person.to_string(), seen);
        }
        Ok(self.seen.get_mut(person).expect("loaded"))
    }
}

impl Inbox {
    pub async fn open(store: Arc<Store>, retention: Retention) -> Result<Self, Error> {
        let index = decode(store.get(keys::INBOX).await?, keys::INBOX)?;
        Ok(Self { store, retention, loaded: tokio::sync::Mutex::new(Loaded { index, ..Loaded::default() }) })
    }

    pub async fn add(&self, incoming: Vec<Incoming>, now: u64) -> Result<(Vec<Incoming>, Vec<Attachment>), Error> {
        let mut loaded = self.loaded.lock().await;
        loaded.trim();
        let mut stored = Vec::new();
        let mut touched = Vec::new();
        for Incoming { person, mut entry } in incoming {
            let seen = loaded.seen(&self.store, &person).await?;
            if seen.contains(&entry.id) {
                continue;
            }
            seen.push_back(entry.id.clone());
            if seen.len() > SEEN {
                seen.pop_front();
            }
            let mut meta = loaded.index.get(&person).copied().unwrap_or_default();
            entry.seq = meta.next;
            entry.received = now;
            meta.next += 1;
            if !entry.mine {
                meta.unread += 1;
            } else {
                meta.read = meta.next;
                meta.unread = 0;
            }
            loaded.index.insert(person.clone(), meta);
            loaded.page(&self.store, &person, entry.seq / PAGE).await?.push(entry.clone());
            touched.push((person.clone(), entry.seq / PAGE));
            stored.push(Incoming { person, entry });
        }
        let mut dropped = Vec::new();
        let people: Vec<String> = touched.iter().map(|(p, _)| p.clone()).collect();
        for person in people {
            dropped.extend(self.prune(&mut loaded, &person, now, &mut touched).await?);
        }
        touched.sort();
        touched.dedup();
        for (person, page) in &touched {
            self.write_page(&loaded, person, *page);
        }
        for person in touched.iter().map(|(p, _)| p).collect::<std::collections::BTreeSet<_>>() {
            if let Some(seen) = loaded.seen.get(person) {
                self.store.later(&keys::seen(person), encode(seen), StorageKind::State);
            }
        }
        self.store.later(keys::INBOX, encode(&loaded.index), StorageKind::State);
        Ok((stored, dropped))
    }

    fn write_page(&self, loaded: &Loaded, person: &str, page: u64) {
        match loaded.pages.get(&(person.to_string(), page)) {
            Some(entries) if !entries.is_empty() => self.store.later(&keys::page(person, page), encode(entries), StorageKind::State),
            _ => self.store.later_delete(&keys::page(person, page)),
        }
    }

    async fn prune(&self, loaded: &mut Loaded, person: &str, now: u64, touched: &mut Vec<(String, u64)>) -> Result<Vec<Attachment>, Error> {
        let Some(mut meta) = loaded.index.get(person).copied() else { return Ok(Vec::new()) };
        let cutoff = self.retention.days.map(|days| now.saturating_sub(u64::from(days) * DAY));
        let floor = self.retention.per_conversation.map(|keep| meta.next.saturating_sub(keep));
        let mut dropped = Vec::new();
        while meta.first < meta.next {
            let page = meta.first / PAGE;
            let entries = loaded.page(&self.store, person, page).await?;
            let before = entries.len();
            let (gone, kept): (Vec<InboxEntry>, Vec<InboxEntry>) = std::mem::take(entries)
                .into_iter()
                .partition(|e| floor.is_some_and(|f| e.seq < f) || cutoff.is_some_and(|c| e.received < c));
            *entries = kept;
            if gone.is_empty() && before > 0 {
                break;
            }
            dropped.extend(gone.into_iter().flat_map(|e| e.attachments));
            touched.push((person.to_string(), page));
            match entries.first() {
                Some(first) => {
                    meta.first = first.seq;
                    break;
                }
                None => meta.first = (page + 1) * PAGE,
            }
        }
        meta.first = meta.first.min(meta.next);
        meta.read = meta.read.max(meta.first);
        meta.unread = meta.unread.min(meta.next - meta.read);
        loaded.index.insert(person.to_string(), meta);
        Ok(dropped)
    }

    pub async fn prune_all(&self, now: u64) -> Result<Vec<Attachment>, Error> {
        let mut loaded = self.loaded.lock().await;
        let people: Vec<String> = loaded.index.keys().cloned().collect();
        let (mut dropped, mut touched) = (Vec::new(), Vec::new());
        for person in people {
            dropped.extend(self.prune(&mut loaded, &person, now, &mut touched).await?);
        }
        for (person, page) in &touched {
            self.write_page(&loaded, person, *page);
        }
        self.store.later(keys::INBOX, encode(&loaded.index), StorageKind::State);
        Ok(dropped)
    }

    pub async fn conversations(&self) -> Result<Vec<Conversation>, Error> {
        let mut loaded = self.loaded.lock().await;
        let index: Vec<(String, Meta)> = loaded.index.iter().map(|(p, m)| (p.clone(), *m)).collect();
        let mut conversations = Vec::new();
        for (person, meta) in index {
            let last = match meta.next.checked_sub(1).filter(|last| *last >= meta.first) {
                Some(last) => loaded.page(&self.store, &person, last / PAGE).await?.last().cloned(),
                None => None,
            };
            conversations.push(Conversation { person, count: meta.next - meta.first, unread: meta.unread, last, muted: false });
        }
        conversations.sort_by_key(|c| std::cmp::Reverse(c.last.as_ref().map_or(0, |e| e.received)));
        Ok(conversations)
    }

    pub async fn messages(&self, person: &str, before: Option<u64>, limit: u32) -> Result<Vec<InboxEntry>, Error> {
        let mut loaded = self.loaded.lock().await;
        loaded.trim();
        let Some(meta) = loaded.index.get(person).copied() else { return Ok(Vec::new()) };
        let mut until = before.unwrap_or(meta.next).min(meta.next);
        let mut found = Vec::new();
        while found.len() < limit as usize && until > meta.first {
            let page = (until - 1) / PAGE;
            let entries = loaded.page(&self.store, person, page).await?;
            found.extend(entries.iter().rev().filter(|e| e.seq < until).take(limit as usize - found.len()).cloned());
            until = page * PAGE;
        }
        Ok(found)
    }

    async fn all(&self, loaded: &mut Loaded, person: &str) -> Result<Vec<InboxEntry>, Error> {
        let Some(meta) = loaded.index.get(person).copied() else { return Ok(Vec::new()) };
        let mut all = Vec::new();
        for page in meta.first / PAGE..meta.next.div_ceil(PAGE) {
            all.extend(loaded.page(&self.store, person, page).await?.iter().cloned());
        }
        Ok(all)
    }

    pub async fn digests(&self) -> Result<Vec<(String, u64, [u8; 16])>, Error> {
        let mut loaded = self.loaded.lock().await;
        loaded.trim();
        let people: Vec<String> = loaded.index.keys().cloned().collect();
        let mut digests = Vec::new();
        for person in people {
            let mut ids: Vec<Vec<u8>> = self.all(&mut loaded, &person).await?.into_iter().map(|e| e.id).collect();
            ids.sort();
            let mut hasher = blake3::Hasher::new_derive_key("burrow conversation digest");
            for id in &ids {
                hasher.update(&(id.len() as u64).to_le_bytes());
                hasher.update(id);
            }
            digests.push((person, ids.len() as u64, hasher.finalize().as_bytes()[..16].try_into().expect("16 bytes")));
        }
        Ok(digests)
    }

    pub async fn ids(&self, person: &str) -> Result<Vec<Vec<u8>>, Error> {
        let mut loaded = self.loaded.lock().await;
        Ok(self.all(&mut loaded, person).await?.into_iter().map(|e| e.id).collect())
    }

    pub async fn missing_from(&self, person: &str, have: &std::collections::HashSet<Vec<u8>>) -> Result<Vec<InboxEntry>, Error> {
        let mut loaded = self.loaded.lock().await;
        Ok(self.all(&mut loaded, person).await?.into_iter().filter(|e| !have.contains(&e.id)).collect())
    }

    pub async fn merge(&self, person: &str, entries: Vec<InboxEntry>, now: u64) -> Result<(usize, Vec<Attachment>), Error> {
        let mut loaded = self.loaded.lock().await;
        loaded.trim();
        let mut all = self.all(&mut loaded, person).await?;
        let mut known: std::collections::HashSet<Vec<u8>> = all.iter().map(|e| e.id.clone()).collect();
        let fresh: Vec<InboxEntry> = entries.into_iter().filter(|e| known.insert(e.id.clone())).collect();
        if fresh.is_empty() {
            return Ok((0, Vec::new()));
        }
        let mut meta = loaded.index.get(person).copied().unwrap_or_default();
        let unread: std::collections::HashSet<Vec<u8>> =
            all.iter().filter(|e| e.seq >= meta.read && !e.mine).map(|e| e.id.clone()).collect();
        let old_pages = meta.first / PAGE..meta.next.div_ceil(PAGE);
        let seen = loaded.seen(&self.store, person).await?;
        for entry in &fresh {
            seen.push_back(entry.id.clone());
        }
        while seen.len() > SEEN {
            seen.pop_front();
        }
        let added = fresh.len();
        all.extend(fresh);
        all.sort_by_key(|e| e.sent);
        for (at, entry) in all.iter_mut().enumerate() {
            entry.seq = meta.first + at as u64;
        }
        meta.next = meta.first + all.len() as u64;
        meta.read = all.iter().find(|e| unread.contains(&e.id)).map_or(meta.next, |e| e.seq);
        meta.unread = unread.len() as u64;
        let mut touched: Vec<(String, u64)> = old_pages.map(|page| (person.to_string(), page)).collect();
        for page in touched.iter().map(|(_, page)| *page).collect::<Vec<_>>() {
            loaded.pages.insert((person.to_string(), page), Vec::new());
        }
        for entry in all {
            let page = entry.seq / PAGE;
            loaded.pages.entry((person.to_string(), page)).or_default().push(entry);
            touched.push((person.to_string(), page));
        }
        loaded.index.insert(person.to_string(), meta);
        let dropped = self.prune(&mut loaded, person, now, &mut touched).await?;
        touched.sort();
        touched.dedup();
        for (person, page) in &touched {
            self.write_page(&loaded, person, *page);
        }
        if let Some(seen) = loaded.seen.get(person) {
            self.store.later(&keys::seen(person), encode(seen), StorageKind::State);
        }
        self.store.later(keys::INBOX, encode(&loaded.index), StorageKind::State);
        Ok((added, dropped))
    }

    pub async fn mark_read(&self, person: &str, up_to: u64) {
        let mut loaded = self.loaded.lock().await;
        let Some(meta) = loaded.index.get_mut(person) else { return };
        let read = up_to.saturating_add(1).min(meta.next);
        if read <= meta.read {
            return;
        }
        meta.unread = meta.unread.saturating_sub(read - meta.read).min(meta.next - read);
        meta.read = read;
        self.store.later(keys::INBOX, encode(&loaded.index), StorageKind::State);
    }

    pub async fn delivered(&self, person: &str, ids: &[Vec<u8>]) -> Result<Vec<Vec<u8>>, Error> {
        let mut loaded = self.loaded.lock().await;
        let Some(meta) = loaded.index.get(person).copied() else { return Ok(Vec::new()) };
        let mut marked = Vec::new();
        let first = meta.first / PAGE;
        for page in (first..meta.next.div_ceil(PAGE)).rev().take(DELIVERY_PAGES) {
            let entries = loaded.page(&self.store, person, page).await?;
            let mut changed = false;
            for entry in entries.iter_mut().filter(|e| e.mine && !e.delivered && ids.contains(&e.id)) {
                entry.delivered = true;
                marked.push(entry.id.clone());
                changed = true;
            }
            if changed {
                self.write_page(&loaded, person, page);
            }
            if marked.len() == ids.len() {
                break;
            }
        }
        Ok(marked)
    }

    pub async fn named(&self, hashes: &std::collections::HashSet<Vec<u8>>) -> Result<std::collections::HashSet<Vec<u8>>, Error> {
        let mut named = std::collections::HashSet::new();
        let mut loaded = self.loaded.lock().await;
        let conversations: Vec<(String, u64, u64)> =
            loaded.index.iter().map(|(p, m)| (p.clone(), m.first / PAGE, m.next.div_ceil(PAGE))).collect();
        for (person, first, next) in conversations {
            for page in first..next {
                let entries = loaded.page(&self.store, &person, page).await?;
                named.extend(entries.iter().flat_map(|e| &e.attachments).filter(|a| hashes.contains(&a.hash)).map(|a| a.hash.clone()));
            }
            loaded.trim();
        }
        Ok(named)
    }

    pub async fn forget(&self, person: &str) -> Result<Vec<Attachment>, Error> {
        let mut loaded = self.loaded.lock().await;
        let Some(meta) = loaded.index.remove(person) else { return Ok(Vec::new()) };
        let mut dropped = Vec::new();
        for page in meta.first / PAGE..meta.next.div_ceil(PAGE) {
            dropped.extend(loaded.page(&self.store, person, page).await?.drain(..).flat_map(|e| e.attachments));
            loaded.pages.remove(&(person.to_string(), page));
            self.store.later_delete(&keys::page(person, page));
        }
        loaded.seen.remove(person);
        self.store.later_delete(&keys::seen(person));
        self.store.later(keys::INBOX, encode(&loaded.index), StorageKind::State);
        drop(loaded);
        self.store.flush().await?;
        Ok(dropped)
    }
}
