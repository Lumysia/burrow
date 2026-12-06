use std::collections::HashSet;
use std::convert::Infallible;

use p2panda_encryption::Rng;
use p2panda_encryption::crypto::x25519::{PublicKey, SecretKey};
use p2panda_encryption::key_bundle::{Lifetime, LongTermKeyBundle};
use p2panda_encryption::key_manager::{KeyManager, KeyManagerState};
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

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GroupKeys {
    manager: KeyManagerState,
}

impl GroupKeys {
    pub fn new(device: &Device) -> Self {
        let (kem, signing) = device.seeds();
        let manager = KeyManager::init(&SecretKey::from_seeds(kem, signing)).expect("a device key is a key");
        let manager = KeyManager::rotate_prekey(manager, Lifetime::new(PREKEY_LIFE), &rng()).expect("a prekey is made");
        Self { manager }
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
