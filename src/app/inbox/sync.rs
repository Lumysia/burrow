use std::collections::HashSet;

use super::{Inbox, InboxEntry, Loaded, PAGE, SEEN, State, changes::newer, encode, state};
use crate::{
    Attachment, Error,
    app::storage::{StorageKind, keys},
};

impl Inbox {
    pub async fn digests(&self) -> Result<Vec<(String, u64, [u8; 16])>, Error> {
        let mut loaded = self.loaded.lock().await;
        loaded.trim();
        let people: Vec<String> = loaded.index.keys().cloned().collect();
        let mut digests = Vec::new();
        for person in people {
            let mut states: Vec<State> = self.all(&mut loaded, &person).await?.iter().map(state).collect();
            states.sort();
            let mut hasher = blake3::Hasher::new_derive_key("burrow conversation digest");
            for (id, retracted, edited) in &states {
                hasher.update(&(id.len() as u64).to_le_bytes());
                hasher.update(id);
                hasher.update(&[u8::from(*retracted)]);
                hasher.update(&edited.to_le_bytes());
            }
            digests.push((person, states.len() as u64, hasher.finalize().as_bytes()[..16].try_into().expect("16 bytes")));
        }
        Ok(digests)
    }

    pub async fn states(&self, person: &str) -> Result<Vec<State>, Error> {
        let mut loaded = self.loaded.lock().await;
        Ok(self.all(&mut loaded, person).await?.iter().map(state).collect())
    }

    pub async fn missing_from(&self, person: &str, have: &HashSet<State>) -> Result<Vec<InboxEntry>, Error> {
        let mut loaded = self.loaded.lock().await;
        Ok(self.all(&mut loaded, person).await?.into_iter().filter(|e| !have.contains(&state(e))).collect())
    }

    pub async fn merge(&self, person: &str, entries: Vec<InboxEntry>, now: u64) -> Result<(usize, Vec<Attachment>), Error> {
        let mut loaded = self.loaded.lock().await;
        loaded.trim();
        let mut all = self.all(&mut loaded, person).await?;
        let forgotten = loaded.forgotten(&self.store, person).await?.clone();
        let read = loaded.index.get(person).map_or(0, |m| m.read);
        let unread: HashSet<Vec<u8>> = all.iter().filter(|e| e.seq >= read && !e.mine).map(|e| e.id.clone()).collect();
        let mut changed = 0;
        let mut dropped = Vec::new();
        for mut incoming in entries.into_iter().filter(|e| !forgotten.hides(e)) {
            match all.iter_mut().find(|e| e.id == incoming.id) {
                Some(existing) => {
                    if newer(&incoming, existing) {
                        dropped.extend(std::mem::take(&mut existing.attachments).into_iter().filter(|a| !incoming.attachments.contains(a)));
                        (existing.text, existing.attachments, existing.edited, existing.retracted) =
                            (incoming.text, incoming.attachments, incoming.edited, incoming.retracted);
                        changed += 1;
                    }
                }
                None => {
                    dropped.extend(loaded.settle(&self.store, person, &mut incoming).await?);
                    incoming.received = now;
                    all.push(incoming);
                    changed += 1;
                }
            }
        }
        if changed == 0 {
            return Ok((0, dropped));
        }
        dropped.extend(self.store_all(&mut loaded, person, all, unread, now).await?);
        Ok((changed, dropped))
    }

    pub(super) async fn store_all(
        &self,
        loaded: &mut Loaded,
        person: &str,
        mut all: Vec<InboxEntry>,
        unread: HashSet<Vec<u8>>,
        now: u64,
    ) -> Result<Vec<Attachment>, Error> {
        let mut meta = loaded.index.get(person).copied().unwrap_or_default();
        let old_pages = meta.first / PAGE..meta.next.div_ceil(PAGE);
        let seen = loaded.seen(&self.store, person).await?;
        for entry in &all {
            if !seen.contains(&entry.id) {
                seen.push_back(entry.id.clone());
            }
        }
        while seen.len() > SEEN {
            seen.pop_front();
        }
        all.sort_by_key(|e| e.sent);
        for (at, entry) in all.iter_mut().enumerate() {
            entry.seq = meta.first + at as u64;
        }
        meta.next = meta.first + all.len() as u64;
        meta.read = all.iter().find(|e| unread.contains(&e.id)).map_or(meta.next, |e| e.seq);
        meta.unread = all.iter().filter(|e| unread.contains(&e.id)).count() as u64;
        let mut touched: Vec<(String, u64)> = old_pages.map(|page| (person.to_string(), page)).collect();
        for (_, page) in &touched {
            loaded.pages.insert((person.to_string(), *page), Vec::new());
        }
        for entry in all {
            let page = entry.seq / PAGE;
            loaded.pages.entry((person.to_string(), page)).or_default().push(entry);
            touched.push((person.to_string(), page));
        }
        loaded.index.insert(person.to_string(), meta);
        let dropped = self.prune(loaded, person, now, &mut touched).await?;
        touched.sort();
        touched.dedup();
        for (person, page) in &touched {
            self.write_page(loaded, person, *page);
        }
        if let Some(seen) = loaded.seen.get(person) {
            self.store.later(&keys::seen(person), encode(seen), StorageKind::State);
        }
        self.store.later(keys::INBOX, encode(&loaded.index), StorageKind::State);
        Ok(dropped)
    }
}
