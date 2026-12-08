use std::collections::{HashSet, VecDeque};

use serde::{Deserialize, Serialize};

use super::{Inbox, InboxEntry, Loaded, PAGE, decode, encode};
use crate::{
    Attachment, Error,
    app::storage::{StorageKind, Store, keys},
};

const PENDING: usize = 256;
const PENDING_LIFE: u64 = 45 * 24 * 60 * 60;
const FORGOTTEN: usize = 4096;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Change {
    pub on: Vec<u8>,
    pub author: String,
    pub text: Option<String>,
    pub at: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Forgotten {
    pub cleared: u64,
    pub ids: VecDeque<Vec<u8>>,
}

impl Forgotten {
    pub fn hides(&self, entry: &InboxEntry) -> bool {
        entry.sent < self.cleared || self.ids.contains(&entry.id)
    }

    fn is_empty(&self) -> bool {
        self.cleared == 0 && self.ids.is_empty()
    }

    fn take(&mut self, other: Forgotten) -> bool {
        let before = self.clone();
        self.cleared = self.cleared.max(other.cleared);
        for id in other.ids {
            if !self.ids.contains(&id) {
                self.ids.push_back(id);
            }
        }
        while self.ids.len() > FORGOTTEN {
            self.ids.pop_front();
        }
        *self != before
    }
}

pub(crate) enum Applied {
    Nothing,
    Waiting,
    Changed(InboxEntry, Vec<Attachment>),
}

pub(crate) fn newer(incoming: &InboxEntry, existing: &InboxEntry) -> bool {
    !existing.retracted && (incoming.retracted || incoming.edited.unwrap_or(0) > existing.edited.unwrap_or(0))
}

fn change_entry(entry: &mut InboxEntry, change: &Change) -> Option<Vec<Attachment>> {
    if entry.author != change.author || entry.retracted {
        return None;
    }
    match &change.text {
        None => {
            entry.retracted = true;
            entry.text.clear();
            entry.reply_to = None;
            entry.edited = None;
            Some(std::mem::take(&mut entry.attachments))
        }
        Some(_) if entry.edited.is_some_and(|at| at >= change.at) => None,
        Some(text) => {
            entry.text.clone_from(text);
            entry.edited = Some(change.at);
            Some(Vec::new())
        }
    }
}

impl Loaded {
    pub(super) async fn forgotten(&mut self, store: &Store, person: &str) -> Result<&mut Forgotten, Error> {
        if !self.forgotten.contains_key(person) {
            let key = keys::forgotten(person);
            let forgotten = decode(store.get(&key).await?, &key)?;
            self.forgotten.insert(person.to_string(), forgotten);
        }
        Ok(self.forgotten.get_mut(person).expect("loaded"))
    }

    async fn pending(&mut self, store: &Store, person: &str) -> Result<&mut Vec<Change>, Error> {
        if !self.pending.contains_key(person) {
            let key = keys::pending(person);
            let pending = decode(store.get(&key).await?, &key)?;
            self.pending.insert(person.to_string(), pending);
        }
        Ok(self.pending.get_mut(person).expect("loaded"))
    }

    pub(super) async fn settle(&mut self, store: &Store, person: &str, entry: &mut InboxEntry) -> Result<Vec<Attachment>, Error> {
        let pending = self.pending(store, person).await?;
        if !pending.iter().any(|c| c.on == entry.id) {
            return Ok(Vec::new());
        }
        let (mine, rest): (Vec<Change>, Vec<Change>) = std::mem::take(pending).into_iter().partition(|c| c.on == entry.id);
        *pending = rest;
        store.later(&keys::pending(person), encode(pending), StorageKind::State);
        let mut dropped = Vec::new();
        for change in mine {
            dropped.extend(change_entry(entry, &change).unwrap_or_default());
        }
        Ok(dropped)
    }
}

impl Inbox {
    pub async fn apply(&self, person: &str, change: Change, now: u64) -> Result<Applied, Error> {
        let mut loaded = self.loaded.lock().await;
        loaded.trim();
        let Some(meta) = loaded.index.get(person).copied() else { return self.wait(&mut loaded, person, change, now).await };
        for page in (meta.first / PAGE..meta.next.div_ceil(PAGE)).rev() {
            let entries = loaded.page(&self.store, person, page).await?;
            let Some(entry) = entries.iter_mut().find(|e| e.id == change.on) else { continue };
            let Some(dropped) = change_entry(entry, &change) else { return Ok(Applied::Nothing) };
            let changed = entry.clone();
            self.write_page(&loaded, person, page);
            return Ok(Applied::Changed(changed, dropped));
        }
        self.wait(&mut loaded, person, change, now).await
    }

    async fn wait(&self, loaded: &mut Loaded, person: &str, change: Change, now: u64) -> Result<Applied, Error> {
        if loaded.forgotten(&self.store, person).await?.ids.contains(&change.on) {
            return Ok(Applied::Nothing);
        }
        let pending = loaded.pending(&self.store, person).await?;
        pending.retain(|c| c.at.saturating_add(PENDING_LIFE) >= now);
        if !pending.contains(&change) {
            pending.push(change);
        }
        let extra = pending.len().saturating_sub(PENDING);
        pending.drain(..extra);
        self.store.later(&keys::pending(person), encode(pending), StorageKind::State);
        Ok(Applied::Waiting)
    }

    pub async fn last_sent(&self, person: &str) -> Result<u64, Error> {
        let mut loaded = self.loaded.lock().await;
        Ok(self.all(&mut loaded, person).await?.iter().map(|e| e.sent).max().unwrap_or(0))
    }

    pub async fn entry(&self, person: &str, id: &[u8]) -> Result<Option<InboxEntry>, Error> {
        let mut loaded = self.loaded.lock().await;
        Ok(self.all(&mut loaded, person).await?.into_iter().find(|e| e.id == id))
    }

    pub async fn forget_ids(&self, person: &str, forgotten: Forgotten, now: u64) -> Result<(usize, Vec<Attachment>), Error> {
        let mut loaded = self.loaded.lock().await;
        loaded.trim();
        let marks = loaded.forgotten(&self.store, person).await?;
        if !marks.take(forgotten) {
            return Ok((0, Vec::new()));
        }
        let marks = marks.clone();
        self.store.later(&keys::forgotten(person), encode(&marks), StorageKind::State);
        let all = self.all(&mut loaded, person).await?;
        let read = loaded.index.get(person).map_or(0, |m| m.read);
        let unread: HashSet<Vec<u8>> = all.iter().filter(|e| e.seq >= read && !e.mine).map(|e| e.id.clone()).collect();
        let (gone, kept): (Vec<InboxEntry>, Vec<InboxEntry>) = all.into_iter().partition(|e| marks.hides(e));
        if gone.is_empty() {
            return Ok((0, Vec::new()));
        }
        let mut dropped: Vec<Attachment> = gone.iter().flat_map(|e| e.attachments.clone()).collect();
        if loaded.index.contains_key(person) {
            dropped.extend(self.store_all(&mut loaded, person, kept, unread, now).await?);
        }
        Ok((gone.len(), dropped))
    }

    pub async fn forgotten(&self) -> Result<Vec<(String, Forgotten)>, Error> {
        let mut loaded = self.loaded.lock().await;
        let people: Vec<String> = loaded.index.keys().cloned().collect();
        let mut all = Vec::new();
        for person in people {
            let marks = loaded.forgotten(&self.store, &person).await?;
            if !marks.is_empty() {
                all.push((person, marks.clone()));
            }
        }
        Ok(all)
    }

    pub(super) fn drop_marks(&self, loaded: &mut Loaded, person: &str) {
        loaded.pending.remove(person);
        loaded.forgotten.remove(person);
        loaded.reads.remove(person);
        self.store.later_delete(&keys::reads(person));
        self.store.later_delete(&keys::pending(person));
        self.store.later_delete(&keys::forgotten(person));
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::app::{
        InboxEntryKind, Retention,
        events::entry,
        inbox::Incoming,
        storage::{MemoryStorage, Store},
    };

    fn said(id: u8, author: &str, sent: u64) -> Incoming {
        Incoming {
            person: "haru".into(),
            entry: entry(vec![id; 16], InboxEntryKind::Direct, author.into(), author == "me", sent, format!("m{id}")),
        }
    }

    async fn texts(inbox: &Inbox) -> Vec<(String, bool)> {
        inbox.messages("haru", None, 50).await.unwrap().into_iter().rev().map(|e| (e.text, e.retracted)).collect()
    }

    #[tokio::test]
    async fn forgotten_messages_stay_forgotten_and_early_changes_wait_for_their_message() {
        let inbox = Inbox::open(Store::new(Arc::new(MemoryStorage::default())), Retention::default()).await.unwrap();
        inbox.add(vec![said(1, "haru", 10), said(2, "me", 11)], 20).await.unwrap();
        let old = inbox.entry("haru", &[2; 16]).await.unwrap().unwrap();
        inbox.forget_ids("haru", Forgotten { cleared: 0, ids: vec![vec![2; 16]].into() }, 21).await.unwrap();
        inbox.merge("haru", vec![old], 22).await.unwrap();
        inbox.add(vec![said(2, "me", 11)], 22).await.unwrap();
        assert_eq!(texts(&inbox).await, [("m1".into(), false)], "neither history nor a late copy brings it back");

        let forged = Change { on: vec![3; 16], author: "cy".into(), text: None, at: 30 };
        let real = Change { on: vec![4; 16], author: "haru".into(), text: None, at: 30 };
        assert!(matches!(inbox.apply("haru", forged, 30).await.unwrap(), Applied::Waiting));
        assert!(matches!(inbox.apply("haru", real, 30).await.unwrap(), Applied::Waiting));
        inbox.add(vec![said(3, "haru", 25), said(4, "haru", 26)], 31).await.unwrap();
        assert_eq!(
            texts(&inbox).await,
            [("m1".into(), false), ("m3".into(), false), (String::new(), true)],
            "a change that came first applies when its message arrives, and only the author's"
        );

        inbox
            .forget_ids("haru", Forgotten { cleared: inbox.last_sent("haru").await.unwrap() + 1, ids: VecDeque::new() }, 40)
            .await
            .unwrap();
        inbox.add(vec![said(5, "haru", 20), said(6, "haru", 41)], 41).await.unwrap();
        assert_eq!(texts(&inbox).await, [("m6".into(), false)], "clearing hides what was sent before it");
    }
}
