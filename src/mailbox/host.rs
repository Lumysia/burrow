use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};

use iroh::{RelayUrl, SecretKey};
use serde::{Deserialize, Serialize};

use super::{
    AHEAD, Answer, Ask, DAY, MAX_BATCH, MAX_FRAME, MailboxLimits, Proof, Registration, Volunteer, client::Relayed, fetch_bytes, mailbox_of,
    register_bytes, verified,
};
use crate::{Error, Settings};

const MAX_BOXES: usize = 16 * 1024;
const MAX_TOKENS: usize = 1024;
const CLOCK: u64 = 10 * 60;
const PROBE_AGAIN: Duration = Duration::from_secs(15);

#[derive(Default, Serialize, Deserialize)]
struct Held {
    tokens: BTreeSet<[u8; 32]>,
    until: u64,
    items: Vec<(u64, [u8; 32], Vec<u8>)>,
}

#[derive(Default, Serialize, Deserialize)]
pub(crate) struct Store {
    boxes: BTreeMap<[u8; 32], Held>,
}

impl Store {
    fn used(&self) -> u64 {
        self.boxes.values().flat_map(|held| &held.items).map(|(_, _, item)| item.len() as u64).sum()
    }

    fn by(&self, sender: &[u8; 32]) -> u64 {
        self.boxes.values().flat_map(|held| &held.items).filter(|(_, from, _)| from == sender).map(|(_, _, item)| item.len() as u64).sum()
    }

    fn sweep(&mut self, limits: &MailboxLimits, now: u64) {
        let keep = u64::from(limits.keep_days) * DAY;
        for held in self.boxes.values_mut() {
            held.items.retain(|(at, _, _)| now < at + keep);
        }
        self.boxes.retain(|_, held| now < held.until + keep || !held.items.is_empty());
    }

    pub(crate) fn answer(&mut self, ask: Ask, limits: &MailboxLimits, now: u64) -> Answer {
        self.sweep(limits, now);
        let refused = |why: &str| Answer::Refused(why.into());
        match ask {
            Ask::Register(registrations) => {
                if registrations.len() > MAX_BATCH {
                    return refused("too many at once");
                }
                for Registration { owner, tokens, until, signature } in registrations {
                    let Some(key) = verified(&owner, &register_bytes(&owner, &tokens, until), &signature) else {
                        return refused("bad signature");
                    };
                    if tokens.len() > MAX_TOKENS || until > now + (AHEAD + 2) * DAY || until < now {
                        return refused("out of bounds");
                    }
                    let mailbox = mailbox_of(&key);
                    if !self.boxes.contains_key(&mailbox) && self.boxes.len() >= MAX_BOXES {
                        return refused("this mailbox is full");
                    }
                    let held = self.boxes.entry(mailbox).or_default();
                    (held.tokens, held.until) = (tokens.into_iter().collect(), until);
                }
                Answer::Done
            }
            Ask::Deposit { mailbox, token, item } => {
                let sender = super::token_hash(&token);
                if item.len() as u64 > limits.max_item_bytes {
                    return refused("too big for this mailbox");
                }
                if self.used() + item.len() as u64 > limits.total_bytes || self.by(&sender) + item.len() as u64 > limits.per_sender_bytes {
                    return refused("this mailbox is full");
                }
                match self.boxes.get_mut(&mailbox) {
                    Some(held) if held.tokens.contains(&sender) && now <= held.until => {
                        held.items.push((now, sender, item));
                        Answer::Done
                    }
                    _ => refused("not taken here"),
                }
            }
            Ask::Fetch(proofs) => {
                if proofs.len() > MAX_BATCH {
                    return refused("too many at once");
                }
                let mut items = Vec::new();
                for Proof { owner, at, signature } in proofs {
                    let Some(key) = verified(&owner, &fetch_bytes(&owner, at), &signature) else { return refused("bad signature") };
                    if at.abs_diff(now) > CLOCK {
                        return refused("clock too far off");
                    }
                    let taken = self.boxes.get_mut(&mailbox_of(&key)).map(|held| std::mem::take(&mut held.items)).unwrap_or_default();
                    items.extend(taken.into_iter().map(|(_, _, item)| item));
                }
                Answer::Items(items)
            }
        }
    }
}

pub(crate) struct Host {
    relayed: Relayed,
    task: tokio::task::JoinHandle<()>,
}

impl Host {
    pub(crate) async fn start(settings: &Settings, volunteer: &Volunteer, path: Option<PathBuf>) -> Result<Self, Error> {
        if settings.relays == crate::Relays::None {
            return Err(Error::Refused("a mailbox is reached through relays; choose relays".into()));
        }
        let relayed = super::client::relayed(settings, SecretKey::from_bytes(&volunteer.secret), true).await?;
        let stored =
            path.as_ref().and_then(|path| std::fs::read(path).ok()).and_then(|bytes| crate::strict::<Store>(&bytes)).unwrap_or_default();
        let store = Arc::new(Mutex::new(stored));
        let (endpoint, limits) = (relayed.endpoint.clone(), volunteer.limits);
        let task = tokio::spawn(async move {
            while let Some(incoming) = endpoint.accept().await {
                let (store, path) = (store.clone(), path.clone());
                tokio::spawn(async move {
                    let Ok(accepting) = incoming.accept() else { return };
                    let Ok(Ok(connection)) = tokio::time::timeout(Duration::from_secs(20), accepting).await else { return };
                    let Ok((mut send, mut receive)) = connection.accept_bi().await else { return };
                    let Ok(bytes) = receive.read_to_end(MAX_FRAME).await else { return };
                    let answer = match crate::strict::<Ask>(&bytes) {
                        Some(ask) => {
                            let mut store = store.lock().expect("store");
                            let answer = store.answer(ask, &limits, crate::now());
                            if let Some(path) = &path {
                                let temp = path.with_extension("tmp");
                                if std::fs::write(&temp, postcard::to_stdvec(&*store).expect("encodes")).is_ok() {
                                    let _ = std::fs::rename(&temp, path);
                                }
                            }
                            answer
                        }
                        None => Answer::Refused("not a mailbox question".into()),
                    };
                    let _ = send.write_all(&postcard::to_stdvec(&answer).expect("encodes")).await;
                    let _ = send.finish();
                    let _ = connection.closed().await;
                });
            }
        });
        Ok(Self { relayed, task })
    }

    pub(crate) async fn relay(&self, wait: Duration) -> Option<RelayUrl> {
        let endpoint = &self.relayed.endpoint;
        let look = async {
            loop {
                let asked = tokio::time::Instant::now();
                while asked.elapsed() < PROBE_AGAIN {
                    if let Some(url) = endpoint.addr().relay_urls().next() {
                        return url.clone();
                    }
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
                endpoint.network_change().await;
            }
        };
        tokio::time::timeout(wait, look).await.ok()
    }

    pub(crate) fn id(&self) -> iroh::EndpointId {
        self.relayed.endpoint.id()
    }

    pub(crate) async fn close(self) {
        self.task.abort();
        self.relayed.endpoint.close().await;
    }
}
