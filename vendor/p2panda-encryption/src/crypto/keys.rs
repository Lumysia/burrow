// SPDX-License-Identifier: MIT OR Apache-2.0

use std::fmt;
use std::hash::{Hash, Hasher};

use burrow_suite::{KemPublic, KemSecret, SUITE_1, SigningKey, VerifyingKey, derive};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use thiserror::Error;
use zeroize::{Zeroize, Zeroizing};

use crate::{Rng, RngError};

pub const SECRET_KEY_SIZE: usize = 32;

pub struct SecretKey {
    kem: KemSecret,
    signing: SigningKey,
}

#[derive(Serialize, Deserialize, Zeroize)]
struct Seeds {
    kem: [u8; SECRET_KEY_SIZE],
    signing: [u8; SECRET_KEY_SIZE],
}

impl SecretKey {
    #[cfg(not(feature = "test_utils"))]
    pub(crate) fn from_bytes(bytes: [u8; SECRET_KEY_SIZE]) -> Self {
        Self::derive(bytes)
    }

    #[cfg(feature = "test_utils")]
    pub fn from_bytes(bytes: [u8; SECRET_KEY_SIZE]) -> Self {
        Self::derive(bytes)
    }

    fn derive(seed: [u8; SECRET_KEY_SIZE]) -> Self {
        let seed = Zeroizing::new(seed);
        let kem = Zeroizing::new(derive(SUITE_1, "p2panda kem key", &[seed.as_slice()]));
        let signing = Zeroizing::new(derive(SUITE_1, "p2panda signing key", &[seed.as_slice()]));
        Self::from_seeds(&kem, &signing)
    }

    pub fn from_seeds(kem: &[u8; SECRET_KEY_SIZE], signing: &[u8; SECRET_KEY_SIZE]) -> Self {
        Self {
            kem: KemSecret::from_seed(SUITE_1, kem).expect("suite 1 is spoken"),
            signing: SigningKey::from_seed(SUITE_1, signing).expect("suite 1 is spoken"),
        }
    }

    pub fn from_rng(rng: &Rng) -> Result<Self, RngError> {
        Ok(Self::from_bytes(rng.random_array()?))
    }

    pub fn verifying_key(&self) -> Result<PublicKey, KeyError> {
        Ok(PublicKey::new(self.kem.public(), self.signing.public()))
    }

    pub(crate) fn kem(&self) -> &KemSecret {
        &self.kem
    }

    pub(crate) fn signing(&self) -> &SigningKey {
        &self.signing
    }
}

impl Clone for SecretKey {
    fn clone(&self) -> Self {
        Self::from_seeds(self.kem.seed(), self.signing.seed())
    }
}

impl PartialEq for SecretKey {
    fn eq(&self, other: &Self) -> bool {
        self.kem.seed() == other.kem.seed() && self.signing.seed() == other.signing.seed()
    }
}

impl Eq for SecretKey {}

impl fmt::Debug for SecretKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("SecretKey")
    }
}

impl Serialize for SecretKey {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        Zeroizing::new(Seeds {
            kem: *self.kem.seed(),
            signing: *self.signing.seed(),
        })
        .serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for SecretKey {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let seeds = Zeroizing::new(Seeds::deserialize(deserializer)?);
        Ok(Self::from_seeds(&seeds.kem, &seeds.signing))
    }
}

#[derive(Clone, Debug)]
pub struct PublicKey {
    kem: KemPublic,
    signing: VerifyingKey,
    fingerprint: [u8; 32],
}

#[derive(Serialize, Deserialize)]
struct Keys {
    kem: KemPublic,
    signing: VerifyingKey,
}

impl PublicKey {
    pub fn new(kem: KemPublic, signing: VerifyingKey) -> Self {
        let mut key = Self {
            kem,
            signing,
            fingerprint: [0; 32],
        };
        key.fingerprint = derive(SUITE_1, "p2panda public key", &[&key.to_bytes()]);
        key
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.fingerprint
    }

    pub fn kem(&self) -> &KemPublic {
        &self.kem
    }

    pub fn signing(&self) -> &VerifyingKey {
        &self.signing
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let kem = self.kem.to_tagged().bytes;
        let signing = self.signing.to_tagged().bytes;
        [
            &(kem.len() as u32).to_be_bytes()[..],
            &kem,
            &(signing.len() as u32).to_be_bytes(),
            &signing,
        ]
        .concat()
    }

    pub fn to_hex(&self) -> String {
        hex::encode(self.fingerprint)
    }
}

impl PartialEq for PublicKey {
    fn eq(&self, other: &Self) -> bool {
        self.fingerprint == other.fingerprint
    }
}

impl Eq for PublicKey {}

impl Hash for PublicKey {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.fingerprint.hash(state);
    }
}

impl Serialize for PublicKey {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        Keys {
            kem: self.kem.clone(),
            signing: self.signing.clone(),
        }
        .serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for PublicKey {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let keys = Keys::deserialize(deserializer)?;
        Ok(Self::new(keys.kem, keys.signing))
    }
}

impl fmt::Display for PublicKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.to_hex())
    }
}

#[derive(Debug, Error)]
pub enum KeyError {
    #[error("invalid key")]
    InvalidKey,
}

#[cfg(test)]
mod tests {
    use crate::crypto::Rng;

    use super::SecretKey;

    #[test]
    fn the_same_secret_gives_the_same_keys() {
        let rng = Rng::from_seed([1; 32]);
        let bytes = rng.random_array().unwrap();
        let (a, b) = (SecretKey::from_bytes(bytes), SecretKey::from_bytes(bytes));
        assert_eq!(a.verifying_key().unwrap(), b.verifying_key().unwrap());
        let other = SecretKey::from_bytes(rng.random_array().unwrap());
        assert_ne!(a.verifying_key().unwrap(), other.verifying_key().unwrap());
    }
}
