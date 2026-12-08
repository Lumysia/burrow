use std::collections::BTreeMap;

use iroh::EndpointId;
use serde::{Deserialize, Serialize};

use crate::{
    Device, DevicePublic,
    suite::{KemPublic, KemSecret, SUITE_1, Tagged, random},
};

const DAY: u64 = 24 * 60 * 60;
const EVERY: u64 = 7 * DAY;
const FRESH: u64 = 10 * DAY;
const KEEP: u64 = 70 * DAY;
const CONTEXT: &str = "burrow receive key";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReceiveKey {
    pub device: EndpointId,
    pub made: u64,
    pub kem: KemPublic,
    signature: Tagged,
}

fn body(device: &EndpointId, made: u64, kem: &KemPublic) -> Vec<u8> {
    postcard::to_stdvec(&(device, made, kem)).expect("a receive key encodes")
}

impl ReceiveKey {
    fn verify(&self, public: &DevicePublic) -> bool {
        self.device == public.endpoint && public.signing.verify(CONTEXT, &body(&self.device, self.made, &self.kem), &self.signature).is_ok()
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ReceiveKeys {
    device: Option<EndpointId>,
    seeds: Vec<(u64, [u8; 32])>,
    current: Option<ReceiveKey>,
    theirs: BTreeMap<EndpointId, ReceiveKey>,
}

impl ReceiveKeys {
    pub fn rotate(&mut self, device: &Device, now: u64) -> Option<ReceiveKey> {
        if self.device != Some(device.endpoint()) {
            (self.device, self.seeds, self.current) = (Some(device.endpoint()), Vec::new(), None);
        }
        self.seeds.retain(|(made, _)| made.saturating_add(KEEP) >= now);
        if self.current.as_ref().is_some_and(|c| c.made.saturating_add(EVERY) > now && c.made <= now) {
            return None;
        }
        let seed = random::<32>();
        let kem = KemSecret::from_seed(SUITE_1, &seed).expect("a seed makes a key").public();
        let signature = device.sign(CONTEXT, &body(&device.endpoint(), now, &kem));
        let key = ReceiveKey { device: device.endpoint(), made: now, kem, signature };
        self.seeds.push((now, seed));
        self.current = Some(key.clone());
        Some(key)
    }

    pub fn current(&self) -> Option<ReceiveKey> {
        self.current.clone()
    }

    pub fn secrets(&self, device: &EndpointId) -> Vec<KemSecret> {
        if self.device != Some(*device) {
            return Vec::new();
        }
        self.seeds.iter().rev().filter_map(|(_, seed)| KemSecret::from_seed(SUITE_1, seed).ok()).collect()
    }

    pub fn learn(&mut self, key: ReceiveKey, public: &DevicePublic, now: u64) -> bool {
        let fits = key.verify(public) && key.made <= now.saturating_add(crate::identity::SKEW);
        if !fits || self.theirs.get(&key.device).is_some_and(|known| known.made >= key.made) {
            return false;
        }
        self.theirs.insert(key.device, key);
        true
    }

    pub fn sealing_to(&self, public: &DevicePublic, now: u64) -> DevicePublic {
        match self.theirs.get(&public.endpoint).filter(|key| key.made.saturating_add(FRESH) >= now) {
            Some(key) => DevicePublic { kem: key.kem.clone(), ..public.clone() },
            None => public.clone(),
        }
    }

    pub fn keep_only(&mut self, known: impl Fn(&EndpointId) -> bool) {
        self.theirs.retain(|device, _| known(device));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Draft, Item, PersonId};

    #[test]
    fn items_to_a_receive_key_open_only_while_its_secret_is_kept() {
        let (phone, tablet) = (Device::generate(), Device::generate());
        let mut mine = ReceiveKeys::default();
        let key = mine.rotate(&tablet, 1_000).expect("a first key");
        assert!(mine.rotate(&tablet, 1_000 + DAY).is_none(), "one a week");

        let mut theirs = ReceiveKeys::default();
        let mut forged = key.clone();
        forged.made += 1;
        assert!(!theirs.learn(forged, &tablet.public(), 2_000), "a changed key does not verify");
        assert!(!theirs.learn(key.clone(), &phone.public(), 2_000), "nor one from another device");
        assert!(theirs.learn(key.clone(), &tablet.public(), 2_000));
        let to = theirs.sealing_to(&tablet.public(), 2_000);
        assert_eq!(to.kem, key.kem);
        assert_eq!(theirs.sealing_to(&tablet.public(), 1_000 + FRESH + 1).kem, tablet.public().kem, "a stale key is not used");

        let someone = PersonId::of(&crate::Identity::generate().public());
        let draft = Draft { from: someone, to: someone, sent: 2_000, kind: 1, content: b"hi" };
        let item = Item::seal(&phone, draft, &[to]).unwrap();
        let sender = |_: &PersonId, _: &EndpointId| Some(phone.public());
        assert!(item.open(&tablet, &[], sender).is_err(), "the device key alone does not open it");
        assert!(item.open(&tablet, &mine.secrets(&tablet.endpoint()), sender).is_ok());
        mine.rotate(&tablet, 1_000 + KEEP + 1);
        assert!(item.open(&tablet, &mine.secrets(&tablet.endpoint()), sender).is_err(), "once dropped, never again");
    }
}
