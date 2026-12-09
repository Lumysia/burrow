use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use data_encoding::HEXLOWER;
use iroh::EndpointId;
use nostr::prelude::{Event, Filter, Kind, Timestamp};
use tokio::{sync::mpsc, task::JoinSet};

use super::{EXPIRY, KIND, Listing, Read};
use crate::{Error, Settings, board::Nostr};

pub const MAX_LISTINGS: usize = 200;
const STAY: Duration = Duration::from_secs(10 * 60);
const RETRY_FIRST: Duration = Duration::from_secs(2);
const RETRY_MOST: Duration = Duration::from_secs(60);
const SWEEP: Duration = Duration::from_secs(5);
const LOOK_DHT: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 30 });

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Change {
    Listed(Listing),
    Gone(EndpointId),
}

pub struct Watch {
    changes: tokio::sync::Mutex<mpsc::Receiver<Change>>,
    tasks: Mutex<JoinSet<()>>,
}

struct Held {
    listing: Listing,
    expires: u64,
}

#[derive(Default)]
pub(super) struct Board {
    held: HashMap<EndpointId, Held>,
    closed: HashMap<EndpointId, u64>,
    authors: HashMap<[u8; 32], EndpointId>,
}

impl Board {
    pub(super) fn take(&mut self, read: Read) -> Option<Change> {
        let Read { listing, open, author, expires } = read;
        let id = listing.id;
        if self.authors.get(&author).is_some_and(|owner| *owner != id)
            || self.closed.get(&id).is_some_and(|at| listing.updated <= *at)
            || self.held.get(&id).is_some_and(|held| listing.updated <= held.listing.updated)
        {
            return None;
        }
        self.authors.insert(author, id);
        if !open {
            self.closed.insert(id, listing.updated);
            return self.held.remove(&id).map(|_| Change::Gone(id));
        }
        if !self.held.contains_key(&id) && self.held.len() >= MAX_LISTINGS {
            let oldest = self.held.iter().min_by_key(|(_, held)| held.listing.updated).map(|(id, held)| (*id, held.listing.updated))?;
            if oldest.1 >= listing.updated {
                return None;
            }
            self.held.remove(&oldest.0);
        }
        self.held.insert(id, Held { listing: listing.clone(), expires });
        Some(Change::Listed(listing))
    }

    pub(super) fn sweep(&mut self, now: u64) -> Vec<Change> {
        let gone: Vec<EndpointId> = self.held.iter().filter(|(_, held)| held.expires <= now).map(|(id, _)| *id).collect();
        self.closed.retain(|_, at| now < *at + EXPIRY);
        self.authors.retain(|_, id| self.held.contains_key(id) || self.closed.contains_key(id));
        gone.into_iter().filter_map(|id| self.held.remove(&id)).map(|held| Change::Gone(held.listing.id)).collect()
    }
}

impl Watch {
    pub fn start(settings: &Settings, topic: &[u8]) -> Result<Arc<Self>, Error> {
        let (nostr, slots) = super::boards(settings)?;
        let tag = super::topic_tag(topic);
        let (events, mut heard) = mpsc::channel::<Event>(256);
        let (looked, mut seen) = mpsc::channel::<Vec<Read>>(16);
        let (changes, changes_out) = mpsc::channel(256);
        let mut tasks = JoinSet::new();
        if let Some(slots) = slots {
            tasks.spawn(async move {
                loop {
                    if looked.send(super::slots::look(&slots, &tag, crate::now()).await).await.is_err() {
                        return;
                    }
                    tokio::time::sleep(LOOK_DHT).await;
                }
            });
        } else {
            drop(looked);
        }
        let subscriptions: Vec<(url::Url, Arc<Nostr>)> =
            nostr.iter().flat_map(|nostr| nostr.relays().iter().map(|url| (url.clone(), nostr.clone()))).collect();
        for (url, nostr) in subscriptions {
            let events = events.clone();
            tasks.spawn(async move {
                let mut wait = RETRY_FIRST;
                while !events.is_closed() {
                    let since = Timestamp::from(crate::now().saturating_sub(EXPIRY));
                    let filter = Filter::new().kind(Kind::Custom(KIND)).hashtag(HEXLOWER.encode(&tag)).since(since).limit(MAX_LISTINGS);
                    let subscribed = tokio::time::timeout(STAY, nostr.subscribe(&url, &filter, &events)).await;
                    wait = if matches!(subscribed, Ok(false)) { (wait * 2).min(RETRY_MOST) } else { RETRY_FIRST };
                    tokio::time::sleep(wait).await;
                }
            });
        }
        drop(events);
        tasks.spawn(async move {
            let mut board = Board::default();
            let mut sweep = tokio::time::interval(SWEEP);
            let (mut nostr_open, mut dht_open) = (true, true);
            loop {
                let found: Vec<Change> = tokio::select! {
                    event = heard.recv(), if nostr_open => match event {
                        Some(event) => super::read(&event, &tag, crate::now()).and_then(|read| board.take(read)).into_iter().collect(),
                        None => { nostr_open = false; Vec::new() }
                    },
                    reads = seen.recv(), if dht_open => match reads {
                        Some(reads) => reads.into_iter().filter_map(|read| board.take(read)).collect(),
                        None => { dht_open = false; Vec::new() }
                    },
                    _ = sweep.tick() => board.sweep(crate::now()),
                };
                if !(nostr_open || dht_open) {
                    return;
                }
                for change in found {
                    if changes.send(change).await.is_err() {
                        return;
                    }
                }
            }
        });
        Ok(Arc::new(Self { changes: tokio::sync::Mutex::new(changes_out), tasks: Mutex::new(tasks) }))
    }

    pub async fn next(&self) -> Option<Change> {
        self.changes.lock().await.recv().await
    }

    pub fn close(&self) {
        self.tasks.lock().expect("tasks").abort_all();
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        self.close();
    }
}
