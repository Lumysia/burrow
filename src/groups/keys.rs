use std::collections::HashSet;
use std::convert::Infallible;

use p2panda_encryption::Rng;
use p2panda_encryption::crypto::x25519::{PublicKey, SecretKey};
use p2panda_encryption::key_bundle::{Lifetime, LongTermKeyBundle};
use p2panda_encryption::key_manager::{KeyManager, KeyManagerState, PreKeyBundlesState};
use p2panda_encryption::key_registry::KeyRegistry;
use p2panda_encryption::traits::KeyBundle as _;
use p2panda_encryption::traits::{GroupMembership, PreKeyManager};
use serde::{Deserialize, Serialize};

use super::{DeviceId, OpId};
use crate::identity::{Device, DevicePublic};

pub const PREKEY_LIFE: u64 = 180 * 24 * 60 * 60;
pub const PREKEY_REFRESH: u64 = 30 * 24 * 60 * 60;

pub(crate) type Registry = KeyRegistry<DeviceId>;
pub(crate) type Dcgka = p2panda_encryption::data_scheme::dcgka::Dcgka<DeviceId, OpId, Registry, Dgm, KeyManager>;
pub(crate) type DcgkaState = p2panda_encryption::data_scheme::dcgka::DcgkaState<DeviceId, OpId, Registry, Dgm, KeyManager>;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Dgm;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Members(pub Vec<DeviceId>);

impl GroupMembership<DeviceId, OpId> for Dgm {
    type State = Members;
    type Error = Infallible;

    fn create(_me: DeviceId, initial: &[DeviceId]) -> Result<Members, Infallible> {
        Ok(Members(initial.to_vec()))
    }

    fn from_welcome(_me: DeviceId, welcome: Members) -> Result<Members, Infallible> {
        Ok(welcome)
    }

    fn add(members: Members, _adder: DeviceId, _added: DeviceId, _op: OpId) -> Result<Members, Infallible> {
        Ok(members)
    }

    fn remove(members: Members, _remover: DeviceId, _removed: &DeviceId, _op: OpId) -> Result<Members, Infallible> {
        Ok(members)
    }

    fn members(members: &Members) -> Result<HashSet<DeviceId>, Infallible> {
        Ok(members.0.iter().copied().collect())
    }
}

pub(crate) fn rng() -> Rng {
    Rng::default()
}

pub(crate) fn identity_key(device: &DevicePublic) -> PublicKey {
    PublicKey::new(device.kem.clone(), device.signing.clone())
}

#[derive(Clone, Debug)]
pub struct GroupKeys {
    manager: KeyManagerState,
}

fn secret_of(device: &Device) -> SecretKey {
    let (kem, signing) = device.seeds();
    SecretKey::from_seeds(kem, signing)
}

impl GroupKeys {
    pub fn new(device: &Device) -> Self {
        let manager = KeyManager::init(&secret_of(device)).expect("a device key is a key");
        let manager = KeyManager::rotate_prekey(manager, Lifetime::new(PREKEY_LIFE), &rng()).expect("a prekey is made");
        Self { manager }
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(self.manager.prekey_bundles()).expect("encodes")
    }

    pub fn from_bytes(device: &Device, bytes: &[u8]) -> Option<Self> {
        let prekeys: PreKeyBundlesState = crate::strict(bytes)?;
        let manager = KeyManager::init_from_prekey_bundles(&secret_of(device), prekeys).ok()?;
        KeyManager::prekey_bundle(&manager).ok()?;
        Some(Self { manager })
    }

    pub fn bundle(&self) -> LongTermKeyBundle {
        KeyManager::prekey_bundle(&self.manager).expect("there is always a prekey")
    }

    pub fn refresh(&mut self, now: u64) -> bool {
        if self.bundle().lifetime().not_after() > now + PREKEY_LIFE - PREKEY_REFRESH {
            return false;
        }
        let manager = KeyManager::remove_expired(self.manager.clone());
        self.manager = KeyManager::rotate_prekey(manager, Lifetime::new(PREKEY_LIFE), &rng()).expect("a prekey is made");
        true
    }

    pub(crate) fn manager(&self) -> KeyManagerState {
        self.manager.clone()
    }
}

pub(crate) mod without_keys {
    use std::collections::HashMap;

    use p2panda_encryption::crypto::x25519::SecretKey;
    use p2panda_encryption::key_bundle::LongTermKeyBundle;
    use p2panda_encryption::key_manager::KeyManager;
    use p2panda_encryption::key_registry::KeyRegistryState;
    use p2panda_encryption::two_party::TwoPartyState;
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    use super::{DcgkaState, DeviceId, Members};

    #[derive(Serialize)]
    struct Out<'a> {
        pki: &'a KeyRegistryState<DeviceId>,
        my_id: DeviceId,
        two_party: &'a HashMap<DeviceId, TwoPartyState<LongTermKeyBundle>>,
        dgm: &'a Members,
    }

    #[derive(Deserialize)]
    struct In {
        pki: KeyRegistryState<DeviceId>,
        my_id: DeviceId,
        two_party: HashMap<DeviceId, TwoPartyState<LongTermKeyBundle>>,
        dgm: Members,
    }

    pub fn serialize<S: Serializer>(state: &DcgkaState, serializer: S) -> Result<S::Ok, S::Error> {
        Out { pki: &state.pki, my_id: state.my_id, two_party: &state.two_party, dgm: &state.dgm }.serialize(serializer)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<DcgkaState, D::Error> {
        let In { pki, my_id, two_party, dgm } = In::deserialize(deserializer)?;
        let my_keys = KeyManager::init(&SecretKey::from_seeds(&[0; 32], &[0; 32])).map_err(serde::de::Error::custom)?;
        Ok(DcgkaState { pki, my_keys, my_id, two_party, dgm })
    }
}
