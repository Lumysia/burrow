use iroh::EndpointId;
use serde::{Deserialize, Serialize};

use crate::{
    Device, DevicePublic, PersonId,
    suite::{CryptoError, SUITE_1, Tagged, aead_open, aead_seal, derive, random},
};

pub const MAX_WRAPS: usize = 64;
pub const MAX_CONTENT: usize = 48 * 1024;
pub const MAX_ITEM: usize = crate::messages::MAX_MESSAGE - 4096;
const VERSION: u8 = 2;
const SIGNED: &str = "burrow item";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Item {
    version: u8,
    suite: u16,
    pub id: [u8; 16],
    commit: [u8; 32],
    wraps: Vec<Wrap>,
    body: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Wrap {
    ciphertext: Tagged,
    key: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
struct Signed {
    from: PersonId,
    device: EndpointId,
    to: PersonId,
    sent: u64,
    kind: u16,
    content: Vec<u8>,
    signature: Tagged,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Opened {
    pub id: [u8; 16],
    pub from: PersonId,
    pub device: EndpointId,
    pub to: PersonId,
    pub sent: u64,
    pub kind: u16,
    pub content: Vec<u8>,
}

fn wraps_digest(suite: u16, id: &[u8; 16], commit: &[u8; 32], wraps: &[Wrap]) -> [u8; 32] {
    let encoded = postcard::to_stdvec(wraps).expect("wraps encode");
    derive(suite, "item wraps", &[id, commit, &encoded])
}

fn commitment(suite: u16, key: &[u8; 32]) -> [u8; 32] {
    derive(suite, "item commit", &[key])
}

fn statement(id: &[u8; 16], wraps: &[u8; 32], signed: &Signed) -> Vec<u8> {
    postcard::to_stdvec(&(id, wraps, &signed.from, &signed.device, &signed.to, signed.sent, signed.kind, &signed.content))
        .expect("a statement encodes")
}

fn wrap_key(suite: u16, shared: &[u8; 32], id: &[u8; 16], ciphertext: &Tagged, recipient: &EndpointId) -> [u8; 32] {
    let sealed = blake3::hash(&ciphertext.bytes);
    derive(suite, "item key", &[shared, id, sealed.as_bytes(), recipient.as_bytes()])
}

pub struct Draft<'a> {
    pub from: PersonId,
    pub to: PersonId,
    pub sent: u64,
    pub kind: u16,
    pub content: &'a [u8],
}

impl Item {
    pub fn seal(device: &Device, draft: Draft, recipients: &[DevicePublic]) -> Result<Self, CryptoError> {
        let Draft { from, to, sent, kind, content } = draft;
        if recipients.is_empty() || recipients.len() > MAX_WRAPS || content.len() > MAX_CONTENT {
            return Err(CryptoError::Malformed);
        }
        let (suite, id, key) = (SUITE_1, random::<16>(), random::<32>());
        let wraps: Vec<Wrap> = recipients
            .iter()
            .map(|recipient| {
                let (ciphertext, shared) = recipient.kem.encapsulate();
                let sealing = wrap_key(suite, &shared, &id, &ciphertext, &recipient.endpoint);
                Wrap { key: aead_seal(&sealing, 0, &id, &key), ciphertext }
            })
            .collect();
        let commit = commitment(suite, &key);
        let digest = wraps_digest(suite, &id, &commit, &wraps);
        let mut signed = Signed {
            from,
            device: device.endpoint(),
            to,
            sent,
            kind,
            content: content.to_vec(),
            signature: Tagged { suite, bytes: Vec::new() },
        };
        signed.signature = device.sign(SIGNED, &statement(&id, &digest, &signed));
        let plain = postcard::to_stdvec(&signed).expect("an item encodes");
        let body = aead_seal(&derive(suite, "item body", &[&key]), 0, &digest, &plain);
        let item = Self { version: VERSION, suite, id, commit, wraps, body };
        if postcard::to_stdvec(&item).map_or(true, |bytes| bytes.len() > MAX_ITEM) {
            return Err(CryptoError::Malformed);
        }
        Ok(item)
    }

    pub fn open(
        &self,
        device: &Device,
        sender: impl FnOnce(&PersonId, &EndpointId) -> Option<DevicePublic>,
    ) -> Result<Opened, CryptoError> {
        if self.version != VERSION || self.suite != SUITE_1 || self.wraps.len() > MAX_WRAPS {
            return Err(CryptoError::Malformed);
        }
        let key = self
            .wraps
            .iter()
            .filter(|wrap| wrap.ciphertext.suite == self.suite)
            .find_map(|wrap| {
                let shared = device.decapsulate(&wrap.ciphertext).ok()?;
                let opening = wrap_key(self.suite, &shared, &self.id, &wrap.ciphertext, &device.endpoint());
                let key = aead_open(&opening, 0, &self.id, &wrap.key).ok()?;
                <[u8; 32]>::try_from(key.as_slice()).ok()
            })
            .ok_or(CryptoError::Open)?;
        if !bool::from(subtle::ConstantTimeEq::ct_eq(commitment(self.suite, &key).as_slice(), self.commit.as_slice())) {
            return Err(CryptoError::Open);
        }
        let digest = wraps_digest(self.suite, &self.id, &self.commit, &self.wraps);
        let plain = aead_open(&derive(self.suite, "item body", &[&key]), 0, &digest, &self.body)?;
        let signed: Signed = crate::strict(&plain).ok_or(CryptoError::Malformed)?;
        let public = sender(&signed.from, &signed.device).ok_or(CryptoError::Signature)?;
        if public.endpoint != signed.device {
            return Err(CryptoError::Signature);
        }
        public.signing.verify(SIGNED, &statement(&self.id, &digest, &signed), &signed.signature)?;
        Ok(Opened {
            id: self.id,
            from: signed.from,
            device: signed.device,
            to: signed.to,
            sent: signed.sent,
            kind: signed.kind,
            content: signed.content,
        })
    }
}

pub const QUEUE_PER_DEVICE: usize = 256;
pub const QUEUE_LIFE: u64 = 30 * 24 * 60 * 60;
const HEARD_ITEMS: usize = 16384;
pub const ITEM_SKEW: u64 = 24 * 60 * 60;
pub const ITEM_WINDOW: u64 = QUEUE_LIFE + crate::seeds::MAX_LIFE + ITEM_SKEW;

pub(crate) fn in_window(sent: u64, now: u64) -> bool {
    sent >= now.saturating_sub(ITEM_WINDOW) && sent <= now.saturating_add(ITEM_SKEW)
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
enum Received {
    Pending { sent: u64, from: std::collections::BTreeSet<EndpointId> },
    Kept { sent: u64 },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Taken {
    New,
    Again,
    Kept,
    Full,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ItemQueue {
    items: std::collections::BTreeMap<[u8; 16], Item>,
    waiting: std::collections::BTreeMap<EndpointId, Vec<(u64, [u8; 16])>>,
    received: std::collections::BTreeMap<[u8; 16], Received>,
    receipts: std::collections::BTreeMap<EndpointId, std::collections::BTreeSet<[u8; 16]>>,
    #[serde(skip)]
    reached: std::collections::BTreeSet<(EndpointId, [u8; 16])>,
}

impl ItemQueue {
    pub(crate) fn put(&mut self, endpoint: EndpointId, item: Item, now: u64) {
        let queue = self.waiting.entry(endpoint).or_default();
        queue.retain(|(until, _)| *until > now);
        if !queue.iter().any(|(_, queued)| *queued == item.id) {
            if queue.len() >= QUEUE_PER_DEVICE {
                queue.remove(0);
            }
            queue.push((now.saturating_add(QUEUE_LIFE), item.id));
            self.items.entry(item.id).or_insert(item);
        }
        self.prune();
    }

    fn prune(&mut self) {
        let held: std::collections::BTreeSet<[u8; 16]> = self.waiting.values().flatten().map(|(_, id)| *id).collect();
        self.items.retain(|id, _| held.contains(id));
    }

    fn queued(&self, endpoint: &EndpointId, now: u64) -> impl Iterator<Item = &[u8; 16]> {
        self.waiting.get(endpoint).into_iter().flatten().filter(move |(until, _)| *until > now).map(|(_, id)| id)
    }

    pub(crate) fn waiting_for(&self, endpoint: &EndpointId, now: u64) -> Vec<Item> {
        self.queued(endpoint, now).filter_map(|id| self.items.get(id).cloned()).collect()
    }

    pub(crate) fn unreached_for(&self, endpoint: &EndpointId, now: u64) -> Vec<Item> {
        let unreached = self.queued(endpoint, now).filter(|id| !self.reached.contains(&(*endpoint, **id)));
        unreached.filter_map(|id| self.items.get(id).cloned()).collect()
    }

    pub(crate) fn claim_unreached(&mut self, endpoint: &EndpointId, now: u64) -> Vec<Item> {
        let claimed = self.unreached_for(endpoint, now);
        for item in &claimed {
            self.reached.insert((*endpoint, item.id));
        }
        claimed
    }

    pub(crate) fn unreach(&mut self, endpoint: &EndpointId, ids: &[[u8; 16]]) {
        for id in ids {
            self.reached.remove(&(*endpoint, *id));
        }
    }

    pub(crate) fn holds(&self, endpoint: &EndpointId, id: &[u8; 16]) -> bool {
        self.waiting.get(endpoint).is_some_and(|queue| queue.iter().any(|(_, queued)| queued == id))
    }

    pub(crate) fn reached(&mut self, endpoint: EndpointId, id: [u8; 16]) {
        self.reached.insert((endpoint, id));
    }

    pub(crate) fn unreached(&self, endpoint: &EndpointId, id: &[u8; 16]) -> bool {
        self.holds(endpoint, id) && !self.reached.contains(&(*endpoint, *id))
    }

    pub(crate) fn anywhere(&self, id: &[u8; 16]) -> bool {
        self.waiting.values().any(|queue| queue.iter().any(|(_, queued)| queued == id))
    }

    pub(crate) fn endpoints(&self) -> Vec<EndpointId> {
        self.waiting.keys().copied().collect()
    }

    pub(crate) fn delivered(&mut self, endpoint: &EndpointId, id: &[u8; 16]) {
        self.reached.remove(&(*endpoint, *id));
        if let Some(queue) = self.waiting.get_mut(endpoint) {
            queue.retain(|(_, queued)| queued != id);
            if queue.is_empty() {
                self.waiting.remove(endpoint);
            }
        }
        if !self.anywhere(id) {
            self.items.remove(id);
        }
    }

    pub(crate) fn forget(&mut self, endpoints: &[EndpointId]) {
        for endpoint in endpoints {
            self.waiting.remove(endpoint);
            self.receipts.remove(endpoint);
        }
        self.prune();
    }

    #[cfg(test)]
    fn heard(&self, id: &[u8; 16]) -> bool {
        self.received.contains_key(id)
    }

    pub(crate) fn pending(&self, id: &[u8; 16]) -> bool {
        matches!(self.received.get(id), Some(Received::Pending { .. }))
    }

    pub(crate) fn confirmed(&self, id: &[u8; 16]) -> bool {
        matches!(self.received.get(id), Some(Received::Kept { .. }))
    }

    fn room_for_one(&mut self, now: u64) -> bool {
        if self.received.len() < HEARD_ITEMS {
            return true;
        }
        self.received.retain(|_, received| match received {
            Received::Kept { sent } | Received::Pending { sent, .. } => in_window(*sent, now),
        });
        while self.received.len() >= HEARD_ITEMS {
            let oldest = self
                .received
                .iter()
                .filter_map(|(id, received)| match received {
                    Received::Kept { sent } => Some((*sent, *id)),
                    Received::Pending { .. } => None,
                })
                .min();
            let Some((_, oldest)) = oldest else { return false };
            self.received.remove(&oldest);
        }
        true
    }

    pub(crate) fn kept(&mut self, id: [u8; 16], sent: u64, now: u64) -> bool {
        if self.received.contains_key(&id) || !self.room_for_one(now) {
            return false;
        }
        self.received.insert(id, Received::Kept { sent });
        true
    }

    pub(crate) fn heard_from(&self, id: &[u8; 16], from: Option<EndpointId>) -> bool {
        match self.received.get(id) {
            Some(Received::Pending { from: senders, .. }) => from.is_none_or(|f| senders.contains(&f)),
            Some(Received::Kept { .. }) => true,
            None => false,
        }
    }

    pub(crate) fn take(&mut self, id: [u8; 16], sent: u64, from: Option<EndpointId>, now: u64) -> Taken {
        match self.received.get_mut(&id) {
            Some(Received::Kept { .. }) => return Taken::Kept,
            Some(Received::Pending { from: senders, .. }) => {
                senders.extend(from);
                return Taken::Again;
            }
            None => {}
        }
        if !self.room_for_one(now) {
            return Taken::Full;
        }
        self.received.insert(id, Received::Pending { sent, from: from.into_iter().collect() });
        Taken::New
    }

    pub(crate) fn confirm(&mut self, ids: &[[u8; 16]]) -> Vec<EndpointId> {
        let mut senders = std::collections::BTreeSet::new();
        for id in ids {
            let Some(Received::Pending { sent, from }) = self.received.get(id).cloned() else { continue };
            self.received.insert(*id, Received::Kept { sent });
            for endpoint in from {
                let receipts = self.receipts.entry(endpoint).or_default();
                if receipts.len() < QUEUE_PER_DEVICE {
                    receipts.insert(*id);
                }
                senders.insert(endpoint);
            }
        }
        senders.into_iter().collect()
    }

    pub(crate) fn receipts_for(&self, endpoint: &EndpointId) -> Vec<[u8; 16]> {
        self.receipts.get(endpoint).map(|ids| ids.iter().copied().collect()).unwrap_or_default()
    }

    pub(crate) fn receipts_sent(&mut self, endpoint: &EndpointId, ids: &[[u8; 16]]) {
        if let Some(receipts) = self.receipts.get_mut(endpoint) {
            receipts.retain(|id| !ids.contains(id));
            if receipts.is_empty() {
                self.receipts.remove(endpoint);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Identity;

    fn person() -> (Identity, Device) {
        (Identity::generate(), Device::generate())
    }

    #[test]
    fn only_the_named_devices_open_an_item_and_the_sender_is_checked() {
        let ((sakura, phone), (haru, tablet), (_, stranger)) = (person(), person(), person());
        let item = Item::seal(
            &phone,
            Draft { from: sakura.id(), to: haru.id(), sent: 7, kind: 1, content: b"hello" },
            &[tablet.public(), phone.public()],
        )
        .unwrap();
        let bytes = postcard::to_stdvec(&item).unwrap();
        let item: Item = crate::strict(&bytes).unwrap();

        let known = |p: &PersonId, e: &EndpointId| (*p == sakura.id() && *e == phone.endpoint()).then(|| phone.public());
        let opened = item.open(&tablet, known).unwrap();
        assert_eq!(
            (opened.from, opened.to, opened.sent, opened.kind, opened.content.as_slice()),
            (sakura.id(), haru.id(), 7, 1, &b"hello"[..])
        );
        assert_eq!(item.open(&phone, known).unwrap().id, item.id, "the sender's own devices read it too");
        assert_eq!(item.open(&stranger, known), Err(CryptoError::Open));
        assert_eq!(item.open(&tablet, |_, _| Some(stranger.public())), Err(CryptoError::Signature), "a forged sender fails");
    }

    #[test]
    fn an_item_for_many_devices_is_kept_once_until_the_last_one_takes_it() {
        let (sakura, phone) = person();
        let devices: Vec<Device> = (0..5).map(|_| Device::generate()).collect();
        let publics: Vec<DevicePublic> = devices.iter().map(Device::public).collect();
        let draft = Draft { from: sakura.id(), to: sakura.id(), sent: 7, kind: 1, content: b"hello" };
        let item = Item::seal(&phone, draft, &publics).unwrap();
        let size = postcard::to_stdvec(&item).unwrap().len();
        let (mut queue, now) = (ItemQueue::default(), crate::now());
        for device in &devices {
            queue.put(device.endpoint(), item.clone(), now);
        }
        let kept = postcard::to_stdvec(&queue).unwrap().len();
        assert!(kept < size + 512, "one copy for five devices: {kept} bytes for a {size}-byte item");
        assert_eq!(queue.waiting_for(&devices[4].endpoint(), now), vec![item.clone()]);
        for device in &devices[..4] {
            queue.delivered(&device.endpoint(), &item.id);
        }
        assert_eq!(queue.waiting_for(&devices[4].endpoint(), now), vec![item.clone()], "still held for the last device");
        queue.delivered(&devices[4].endpoint(), &item.id);
        assert!(queue.items.is_empty() && !queue.anywhere(&item.id), "gone once every device took it");
    }

    #[test]
    fn a_taken_item_is_pending_until_confirmed_and_pending_ones_are_never_dropped() {
        let (mut queue, now) = (ItemQueue::default(), crate::now());
        let (phone, tablet) = (Device::generate().endpoint(), Device::generate().endpoint());
        assert_eq!(queue.take([1; 16], now, Some(phone), now), Taken::New);
        assert!(!queue.confirmed(&[1; 16]), "taken in one step, and not kept yet");
        assert_eq!(queue.take([1; 16], now, Some(tablet), now), Taken::Again);
        assert_eq!(queue.confirm(&[[1; 16]]), {
            let mut both = vec![phone, tablet];
            both.sort();
            both
        });
        assert_eq!(queue.take([1; 16], now, Some(phone), now), Taken::Kept);

        let mut full = ItemQueue::default();
        for n in 0..HEARD_ITEMS as u32 {
            let mut id = [0; 16];
            id[..4].copy_from_slice(&n.to_be_bytes());
            assert_eq!(full.take(id, now, None, now), Taken::New);
        }
        assert_eq!(full.take([9; 16], now, None, now), Taken::Full, "refused, so the sender keeps it");
        assert!(full.received.values().all(|r| matches!(r, Received::Pending { .. })), "no pending id was dropped or acknowledged");
        let first = [0; 16];
        full.confirm(&[first]);
        assert_eq!(full.take([9; 16], now, None, now), Taken::New, "a kept id makes room");
        assert!(!full.heard(&first));
    }

    #[test]
    fn an_item_that_would_not_fit_one_message_is_refused_when_sealed() {
        let ((sakura, phone), (haru, _)) = (person(), person());
        let devices: Vec<DevicePublic> = (0..MAX_WRAPS).map(|_| Device::generate().public()).collect();
        let draft = |content| Draft { from: sakura.id(), to: haru.id(), sent: 7, kind: 1, content };
        assert_eq!(Item::seal(&phone, draft(b"hi"), &devices).err(), Some(CryptoError::Malformed), "64 wraps do not fit");
        let item = Item::seal(&phone, draft(&[1; 8 * 1024]), &devices[..16]).unwrap();
        let wire = crate::messages::Wire::Hold { tag: [0; 32], item: Box::new(item), blobs: vec![([0; 32], u64::MAX); 16] };
        assert!(wire.encode().unwrap().len() <= crate::messages::MAX_MESSAGE, "even handed over with every attachment");
    }

    #[test]
    fn a_changed_audience_or_body_does_not_open() {
        let ((sakura, phone), (haru, tablet), (_, other)) = (person(), person(), person());
        let known = |_: &PersonId, _: &EndpointId| Some(phone.public());
        let item =
            Item::seal(&phone, Draft { from: sakura.id(), to: haru.id(), sent: 1, kind: 1, content: b"x" }, &[tablet.public()]).unwrap();
        let mut widened = item.clone();
        let extra =
            Item::seal(&phone, Draft { from: sakura.id(), to: haru.id(), sent: 1, kind: 1, content: b"x" }, &[other.public()]).unwrap();
        widened.wraps.extend(extra.wraps);
        assert!(widened.open(&tablet, known).is_err(), "wraps cannot be added after signing");
        let mut cut = item.clone();
        cut.body.pop();
        assert!(cut.open(&tablet, known).is_err());
        assert!(Item::seal(&phone, Draft { from: sakura.id(), to: haru.id(), sent: 1, kind: 1, content: b"x" }, &[]).is_err());
    }

    #[test]
    fn a_wrap_with_another_key_than_the_commitment_is_refused() {
        let ((sakura, phone), (haru, tablet), (_, other)) = (person(), person(), person());
        let draft = Draft { from: sakura.id(), to: haru.id(), sent: 1, kind: 1, content: b"x" };
        let mut item = Item::seal(&phone, draft, &[tablet.public(), other.public()]).unwrap();
        let (ciphertext, shared) = other.public().kem.encapsulate();
        let sealing = wrap_key(item.suite, &shared, &item.id, &ciphertext, &other.endpoint());
        item.wraps[1] = Wrap { key: aead_seal(&sealing, 0, &item.id, &random::<32>()), ciphertext };
        assert_eq!(item.open(&other, |_, _| Some(phone.public())), Err(CryptoError::Open), "the other key does not match the commitment");
    }

    #[test]
    fn old_and_future_items_are_out_of_the_window_and_ids_are_heard_once() {
        let now = 100 * ITEM_WINDOW;
        assert!(in_window(now, now) && in_window(now - ITEM_WINDOW, now) && in_window(now + ITEM_SKEW, now));
        assert!(!in_window(now - ITEM_WINDOW - 1, now) && !in_window(now + ITEM_SKEW + 1, now));
        let mut queue = ItemQueue::default();
        assert!(queue.kept([1; 16], now, now));
        assert!(!queue.kept([1; 16], now, now + 10));
        assert!(queue.heard(&[1; 16]));
        assert!(queue.kept([2; 16], now + 2 * ITEM_WINDOW, now + 2 * ITEM_WINDOW));
        assert!(queue.room_for_one(now + 2 * ITEM_WINDOW), "when room is needed, ids outside the window go first");
    }
}
