use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Weak},
};

use iroh::EndpointId;
use serde::{Deserialize, Serialize};

use super::{App, BurrowEvent, inbox::InboxEntry};
use crate::{Error, Node};

const IDS_PER_PART: usize = 2048;
const BYTES_PER_PART: usize = 48 * 1024;
const MAX_IDS: usize = 1 << 20;

#[derive(Serialize, Deserialize)]
enum History {
    Digests { digests: Vec<(String, u64, [u8; 16])>, answer: bool },
    Ids { person: String, ids: Vec<Vec<u8>>, last: bool },
    Entries { person: String, entries: Vec<InboxEntry> },
}

type Ids = Vec<Vec<u8>>;

#[derive(Default)]
pub(crate) struct Gathering(std::sync::Mutex<HashMap<(EndpointId, String), Ids>>);

fn encode(history: &History) -> Vec<u8> {
    postcard::to_stdvec(history).expect("history encodes")
}

fn fits(entry: &InboxEntry) -> bool {
    entry.id.len() <= 32 && entry.text.len() <= crate::MAX_TEXT && entry.attachments.len() <= crate::MAX_ATTACHMENTS
}

impl App {
    async fn tell_history(&self, device: EndpointId, history: History) -> Result<(), Error> {
        self.node.send_history(device, encode(&history)).await
    }

    async fn offer_history(&self, device: EndpointId, answer: bool) -> Result<(), Error> {
        let digests = self.inbox.digests().await?;
        self.tell_history(device, History::Digests { digests, answer }).await
    }

    async fn ask_for(&self, device: EndpointId, person: String) -> Result<(), Error> {
        let ids = self.inbox.ids(&person).await?;
        let mut parts: Vec<Vec<Vec<u8>>> = ids.chunks(IDS_PER_PART).map(<[Vec<u8>]>::to_vec).collect();
        if parts.is_empty() {
            parts.push(Vec::new());
        }
        let count = parts.len();
        for (at, ids) in parts.into_iter().enumerate() {
            self.tell_history(device, History::Ids { person: person.clone(), ids, last: at + 1 == count }).await?;
        }
        Ok(())
    }

    async fn answer(&self, device: EndpointId, person: String, have: HashSet<Vec<u8>>) -> Result<(), Error> {
        let missing = self.inbox.missing_from(&person, &have).await?;
        let mut part: Vec<InboxEntry> = Vec::new();
        let mut size = 0;
        for entry in missing {
            let bytes = postcard::to_stdvec(&entry).map_or(0, |b| b.len());
            if !part.is_empty() && size + bytes > BYTES_PER_PART {
                self.tell_history(device, History::Entries { person: person.clone(), entries: std::mem::take(&mut part) }).await?;
                size = 0;
            }
            size += bytes;
            part.push(entry);
        }
        if !part.is_empty() {
            self.tell_history(device, History::Entries { person, entries: part }).await?;
        }
        Ok(())
    }

    pub(crate) async fn take_history(self: &Arc<Self>, device: EndpointId, bytes: Vec<u8>) {
        let Some(history) = crate::strict::<History>(&bytes) else { return };
        let done = match history {
            History::Digests { digests, answer } => match answer {
                true => match self.offer_history(device, false).await {
                    Ok(()) => self.compare(device, digests).await,
                    Err(error) => Err(error),
                },
                false => self.compare(device, digests).await,
            },
            History::Ids { person, ids, last } => {
                let have = {
                    let mut gathering = self.history.0.lock().expect("history");
                    let gathered = gathering.entry((device, person.clone())).or_default();
                    gathered.extend(ids);
                    if gathered.len() > MAX_IDS {
                        gathering.remove(&(device, person.clone()));
                        return;
                    }
                    if !last {
                        return;
                    }
                    gathering.remove(&(device, person.clone())).unwrap_or_default()
                };
                self.answer(device, person, have.into_iter().collect()).await
            }
            History::Entries { person, entries } => {
                let entries: Vec<InboxEntry> = entries.into_iter().filter(fits).collect();
                match self.inbox.merge(&person, entries, crate::now()).await {
                    Ok((0, _)) => Ok(()),
                    Ok((added, dropped)) => {
                        self.forget_attachments(dropped).await;
                        self.emit(BurrowEvent::History { person, added: added as u64 });
                        Ok(())
                    }
                    Err(error) => Err(error),
                }
            }
        };
        if let Err(error) = done {
            self.trouble(error);
        }
    }

    async fn compare(&self, device: EndpointId, theirs: Vec<(String, u64, [u8; 16])>) -> Result<(), Error> {
        let mine: HashMap<String, (u64, [u8; 16])> = self.inbox.digests().await?.into_iter().map(|(p, c, d)| (p, (c, d))).collect();
        let theirs: HashMap<String, (u64, [u8; 16])> = theirs.into_iter().map(|(p, c, d)| (p, (c, d))).collect();
        let differing: HashSet<&String> =
            theirs.iter().filter(|(person, digest)| mine.get(*person) != Some(digest)).map(|(person, _)| person).collect();
        for person in differing {
            self.ask_for(device, person.clone()).await?;
        }
        Ok(())
    }
}

pub(crate) async fn meet_own_devices(me: Weak<App>, node: Arc<Node>) {
    let mut met = node.own_devices_met();
    let me_now = node.id();
    let connected: Vec<EndpointId> = node
        .own_list()
        .map(|list| list.devices().iter().map(|e| e.device.endpoint).filter(|d| *d != me_now && node.connected(d)).collect())
        .unwrap_or_default();
    if let Some(app) = me.upgrade() {
        for device in connected {
            if let Err(error) = app.offer_history(device, true).await {
                app.trouble(error);
            }
        }
    }
    loop {
        let device = match met.recv().await {
            Ok(device) => device,
            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
            Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
        };
        let Some(app) = me.upgrade() else { return };
        if let Err(error) = app.offer_history(device, true).await {
            app.trouble(error);
        }
    }
}
