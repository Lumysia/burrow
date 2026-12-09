use super::*;
use crate::{Item, SeedPolicy, records::PERIOD, seeds::tag};

const MAX_TAGS: usize = 1024;
const SEEDED_BYTES: usize = 48 * 1024;
const HOLDERS: usize = 3;

impl Node {
    pub fn set_seeding(&self, policy: SeedPolicy) {
        self.shared.change(|circle| circle.seeds.set_policy(policy));
    }

    pub fn seeding(&self) -> SeedPolicy {
        self.shared.circle.read().expect("circle").seeds.policy()
    }

    pub(super) async fn seed_out(&self, to: PersonId, item: Item, blobs: Vec<crate::seeds::BlobRef>, pending: bool) {
        let circle = self.circle();
        let myself = self.person() == Some(to);
        let list = if myself { self.own_list() } else { circle.friend(&to).map(|f| f.list.clone()) };
        let Some(list) = list else { return };
        let waiting = |e: &crate::DeviceEntry| {
            if pending { circle.items.holds(&e.device.endpoint, &item.id) } else { circle.items.unreached(&e.device.endpoint, &item.id) }
        };
        let undelivered = list.devices().iter().filter(|e| e.device.endpoint != self.id()).any(waiting);
        if !undelivered {
            return;
        }
        let tag = if myself {
            self.shared.own_tag(now() / PERIOD)
        } else {
            let Some(pair) = circle.pair(&to) else { return };
            tag(&pair, now() / PERIOD)
        };
        let holders: Vec<PersonId> = circle.friends().map(|(p, _)| *p).filter(|p| *p != to).collect();
        let live: Vec<(PersonId, Arc<Session>)> = holders
            .into_iter()
            .filter(|p| !circle.seeds.held_by(&item.id, p))
            .filter_map(|p| Some((p, self.live(&p)?)))
            .take(HOLDERS)
            .collect();
        for (holder, session) in live {
            let hold = Wire::Hold { tag, item: Box::new(item.clone()), blobs: blobs.clone() };
            self.shared.change(|circle| {
                circle.seeds.handed(item.id, tag, to, holder, now());
                for (blob, _) in &blobs {
                    circle.access.allow(*blob, holder);
                }
            });
            if write(&session, &hold).await.is_err() {
                self.shared.change(|circle| circle.seeds.unhanded(&item.id, &holder));
            }
        }
    }

    pub(super) async fn hand_waiting(&self, holder: PersonId, session: &Session) {
        let waiting: Vec<(PersonId, Item)> = {
            let circle = self.shared.circle.read().expect("circle");
            let me = self.person();
            let mut seen = std::collections::BTreeSet::new();
            let mut waiting = Vec::new();
            for endpoint in circle.items.endpoints() {
                let Some(to) = self.shared.owner(&endpoint) else { continue };
                let myself = Some(to) == me;
                if endpoint == self.id()
                    || to == holder
                    || (myself && self.connected(&endpoint))
                    || (!myself && (circle.friend(&to).is_none() || self.live(&to).is_some()))
                {
                    continue;
                }
                for item in circle.items.waiting_for(&endpoint, now()) {
                    if !circle.seeds.held_by(&item.id, &holder) && seen.insert(item.id) {
                        waiting.push((to, item));
                    }
                }
            }
            waiting
        };
        for (to, item) in waiting {
            let tag = if Some(to) == self.person() {
                self.shared.own_tag(now() / PERIOD)
            } else {
                let Some(pair) = self.circle().pair(&to) else { continue };
                tag(&pair, now() / PERIOD)
            };
            self.shared.change(|circle| circle.seeds.handed(item.id, tag, to, holder, now()));
            if write(session, &Wire::Hold { tag, item: Box::new(item.clone()), blobs: Vec::new() }).await.is_err() {
                self.shared.change(|circle| circle.seeds.unhanded(&item.id, &holder));
                return;
            }
        }
    }

    pub(super) async fn hold_blobs(&self, from: PersonId, id: [u8; 16], item: Vec<u8>, blobs: Vec<crate::seeds::BlobRef>, expires: u64) {
        let store = self.shared.blobs.store();
        let Ok(reservation) = self.shared.blobs.reserve(item.len() as u64).await else { return };
        let Ok(temp) = store.add_bytes(item).temp_tag().await else { return };
        if self.shared.blobs.keep_seed(temp.hash(), expires).await.is_err() {
            return;
        }
        drop((temp, reservation));
        for (hash, size) in blobs {
            let hash = iroh_blobs::Hash::from_bytes(hash);
            if self.shared.blobs.complete(hash).await {
                continue;
            }
            let Ok(reservation) = self.shared.blobs.reserve(size).await else { continue };
            if self.shared.blobs.keep_seed(hash, expires).await.is_err() {
                return;
            }
            match self.fetch_from_sender(from, hash, size).await {
                Ok(()) => self.shared.change(|circle| circle.seeds.fetched(&id, *hash.as_bytes())),
                Err(_) => {
                    let _ = self.shared.blobs.release(hash).await;
                }
            }
            drop(reservation);
            let _ = self.shared.blobs.keep_within_cap(Some(hash)).await;
        }
    }

    pub(super) async fn prune_seeds(&self) {
        self.shared.change(|circle| circle.seeds.expire(now()));
        let held = self.shared.circle.read().expect("circle").seeds.blobs_held();
        let _ = self.shared.blobs.prune_seeds(&held, now()).await;
        if let Ok(kept) = self.shared.blobs.tagged().await {
            self.shared.change(|circle| circle.access.keep(&kept));
        }
    }
}

pub(super) async fn ask(session: &Session, shared: &Shared, holder: &PersonId) {
    let today = now() / PERIOD;
    let (days, pairs) = {
        let circle = shared.circle.read().expect("circle");
        let pairs: Vec<[u8; 32]> = circle.pairs().filter(|(p, _)| *p != *holder).map(|(_, pair)| pair).collect();
        (circle.seeds.days_to_ask(holder, today), pairs)
    };
    let own = days.clone().map(|day| shared.own_tag(day));
    let tags: Vec<[u8; 32]> = pairs.iter().flat_map(|pair| days.clone().map(move |day| tag(pair, day))).chain(own).collect();
    for part in tags.chunks(MAX_TAGS) {
        if write(session, &Wire::SeedWanted(part.to_vec())).await.is_err() {
            return;
        }
    }
    shared.change(|circle| circle.seeds.asked(*holder, today));
}

pub(super) async fn answer(session: &Session, shared: &Shared, asker: PersonId, tags: &[[u8; 32]]) {
    let entries = shared.circle.read().expect("circle").seeds.matching_entries(tags, now());
    shared.change(|circle| {
        for blob in entries.iter().flat_map(|e| e.served.iter()) {
            circle.access.allow(*blob, asker);
        }
    });
    let held: Vec<[u8; 32]> = entries.into_iter().map(|e| e.item).collect();
    let mut batch: Vec<Item> = Vec::new();
    let mut bytes = 0;
    for hash in held {
        let Ok(stored) = shared.blobs.store().get_bytes(iroh_blobs::Hash::from_bytes(hash)).await else { continue };
        let Some(item) = crate::strict::<Item>(&stored) else { continue };
        let size = stored.len();
        if !batch.is_empty() && bytes + size > SEEDED_BYTES {
            let _ = write(session, &Wire::Seeded(std::mem::take(&mut batch))).await;
            bytes = 0;
        }
        bytes += size;
        batch.push(item);
    }
    if !batch.is_empty() {
        let _ = write(session, &Wire::Seeded(batch)).await;
    }
}

pub(super) async fn send_drops(session: &Session, shared: &Shared, holder: &PersonId) {
    let drops = shared.circle.read().expect("circle").seeds.drops_for(holder);
    if !drops.is_empty() && write(session, &Wire::Drop(drops)).await.is_ok() {
        shared.change(|circle| circle.seeds.drops_sent(holder));
    }
}

impl Shared {
    pub(super) fn take_hold(&self, from: PersonId, tag: [u8; 32], item: Item, blobs: Vec<crate::seeds::BlobRef>) -> bool {
        let bytes = postcard::to_stdvec(&item).expect("an item encodes");
        let Some(blob_size) = blobs.iter().try_fold(0u64, |sum, (_, s)| sum.checked_add(*s)) else {
            return false;
        };
        let entry = crate::seeds::Entry {
            id: item.id,
            item: *iroh_blobs::Hash::new(&bytes).as_bytes(),
            item_size: bytes.len() as u64,
            blobs: blobs.iter().map(|(h, _)| *h).collect(),
            blob_size,
            served: Vec::new(),
        };
        let id = item.id;
        let Some(expires) = self.change(|circle| circle.seeds.hold(from, tag, entry, now())) else {
            return false;
        };
        if let Some(node) = self.node.get().and_then(std::sync::Weak::upgrade) {
            tokio::spawn(async move { node.hold_blobs(from, id, bytes, blobs, expires).await });
        }
        true
    }

    pub(super) fn take_drops(&self, from: PersonId, drops: Vec<crate::seeds::DropNotice>) {
        self.change(|circle| {
            for (tag, id) in &drops {
                circle.seeds.dropped(&from, tag, std::slice::from_ref(id));
            }
        });
        if let Some(node) = self.node.get().and_then(std::sync::Weak::upgrade) {
            tokio::spawn(async move { node.prune_seeds().await });
        }
    }
}
