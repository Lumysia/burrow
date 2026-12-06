//! Cipher suites (docs/design.md, "Crypto agility"). A suite is a whole set of algorithms under one number, and every
//! key, signature and sealed item carries the number it was made with, so data made under an old suite still reads
//! after a switch, as long as the suite is not below the floor.

use chacha20poly1305::{
    ChaCha20Poly1305, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use ml_dsa::{
    EncodedSignature, EncodedVerifyingKey, MlDsa65,
    common::getrandom::{SysRng, rand_core::UnwrapErr},
};
use serde::{Deserialize, Serialize};
use x_wing::{Decapsulate, Decapsulator, Encapsulate, KeyExport};

/// Suite 1: ML-KEM-768 with X25519 (X-Wing), ML-DSA-65 with Ed25519, ChaCha20-Poly1305 and BLAKE3.
pub const SUITE_1: u16 = 1;
/// What this build speaks, best first.
pub const SUITES: &[u16] = &[SUITE_1];
/// The oldest suite this build accepts. Releases raise it and delete what falls below.
pub const FLOOR: u16 = SUITE_1;

const ML_DSA_KEY: usize = 1952;
const ML_DSA_SIGNATURE: usize = 3309;
const ED25519_KEY: usize = 32;
const ED25519_SIGNATURE: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum CryptoError {
    #[error("suite {0} is not one this build accepts")]
    Suite(u16),
    #[error("a key or a signature is malformed")]
    Malformed,
    #[error("a signature does not verify")]
    Signature,
    #[error("sealed data does not open")]
    Open,
    #[error("no randomness")]
    Random,
}

fn accepted(suite: u16) -> Result<(), CryptoError> {
    if suite >= FLOOR && SUITES.contains(&suite) { Ok(()) } else { Err(CryptoError::Suite(suite)) }
}

/// The best suite both sides speak, none when nothing is in common above the floor.
pub fn choose(theirs: &[u16]) -> Option<u16> {
    SUITES.iter().copied().find(|s| *s >= FLOOR && theirs.contains(s))
}

/// Bytes under the suite that made them.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Tagged {
    pub suite: u16,
    pub bytes: Vec<u8>,
}

/// A hash under its suite: BLAKE3-256 in suite 1.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct Digest {
    pub suite: u16,
    pub bytes: [u8; 32],
}

impl Digest {
    pub fn of(suite: u16, context: &str, data: &[u8]) -> Self {
        Self { suite, bytes: derive(suite, context, &[data]) }
    }
}

/// A key from key material, bound to a suite and a purpose. Each part is length-prefixed, so parts cannot run together.
pub fn derive(suite: u16, context: &str, parts: &[&[u8]]) -> [u8; 32] {
    let mut hasher = blake3::Hasher::new_derive_key(&format!("burrow suite {suite} {context}"));
    for part in parts {
        hasher.update(&(part.len() as u64).to_be_bytes());
        hasher.update(part);
    }
    *hasher.finalize().as_bytes()
}

pub fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).expect("the system has randomness");
    bytes
}

fn signed_message(suite: u16, context: &str, message: &[u8]) -> Vec<u8> {
    [b"burrow hybrid signature".as_slice(), &suite.to_be_bytes(), &(context.len() as u64).to_be_bytes(), context.as_bytes(), message]
        .concat()
}

/// A hybrid signing key, ML-DSA-65 and Ed25519, both from one 32-byte seed.
#[derive(Clone)]
pub struct SigningKey {
    suite: u16,
    seed: [u8; 32],
    ml: Box<ml_dsa::ExpandedSigningKey<MlDsa65>>,
    ed: ed25519_dalek::SigningKey,
}

impl SigningKey {
    pub fn generate() -> Self {
        Self::from_seed(SUITE_1, &random()).expect("suite 1 is spoken")
    }

    pub fn from_seed(suite: u16, seed: &[u8; 32]) -> Result<Self, CryptoError> {
        accepted(suite)?;
        let ml = Box::new(ml_dsa::ExpandedSigningKey::from_seed(&derive(suite, "ml-dsa-65 seed", &[seed]).into()));
        let ed = ed25519_dalek::SigningKey::from_bytes(&derive(suite, "ed25519 seed", &[seed]));
        Ok(Self { suite, seed: *seed, ml, ed })
    }

    pub fn suite(&self) -> u16 {
        self.suite
    }

    pub fn seed(&self) -> &[u8; 32] {
        &self.seed
    }

    pub fn public(&self) -> VerifyingKey {
        VerifyingKey { suite: self.suite, ml: Box::new(self.ml.verifying_key()), ed: self.ed.verifying_key() }
    }

    /// Both halves sign the same message, prefixed with the suite and `context`, the purpose of the signature.
    pub fn sign(&self, context: &str, message: &[u8]) -> Tagged {
        let message = signed_message(self.suite, context, message);
        let ml = self.ml.sign_randomized(&message, b"burrow", &mut SysRng).expect("ML-DSA signs");
        let ed = ed25519_dalek::Signer::sign(&self.ed, &message);
        Tagged { suite: self.suite, bytes: [ml.encode().as_slice(), &ed.to_bytes()].concat() }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct VerifyingKey {
    suite: u16,
    ml: Box<ml_dsa::VerifyingKey<MlDsa65>>,
    ed: ed25519_dalek::VerifyingKey,
}

impl Eq for VerifyingKey {}

impl VerifyingKey {
    pub fn suite(&self) -> u16 {
        self.suite
    }

    pub fn to_tagged(&self) -> Tagged {
        Tagged { suite: self.suite, bytes: [self.ml.encode().as_slice(), self.ed.as_bytes()].concat() }
    }

    pub fn from_tagged(key: &Tagged) -> Result<Self, CryptoError> {
        accepted(key.suite)?;
        let (ml, ed) = key.bytes.split_at_checked(ML_DSA_KEY).ok_or(CryptoError::Malformed)?;
        let ml = EncodedVerifyingKey::<MlDsa65>::try_from(ml).map_err(|_| CryptoError::Malformed)?;
        let ed: &[u8; ED25519_KEY] = ed.try_into().map_err(|_| CryptoError::Malformed)?;
        let ed = ed25519_dalek::VerifyingKey::from_bytes(ed).map_err(|_| CryptoError::Malformed)?;
        Ok(Self { suite: key.suite, ml: Box::new(ml_dsa::VerifyingKey::decode(&ml)), ed })
    }

    pub fn digest(&self) -> Digest {
        Digest::of(self.suite, "verifying key", &self.to_tagged().bytes)
    }

    /// Both halves must verify.
    pub fn verify(&self, context: &str, message: &[u8], signature: &Tagged) -> Result<(), CryptoError> {
        if signature.suite != self.suite {
            return Err(CryptoError::Signature);
        }
        let (ml, ed) = signature.bytes.split_at_checked(ML_DSA_SIGNATURE).ok_or(CryptoError::Malformed)?;
        let ml = EncodedSignature::<MlDsa65>::try_from(ml).map_err(|_| CryptoError::Malformed)?;
        let ml = ml_dsa::Signature::decode(&ml).ok_or(CryptoError::Malformed)?;
        let ed: &[u8; ED25519_SIGNATURE] = ed.try_into().map_err(|_| CryptoError::Malformed)?;
        let message = signed_message(self.suite, context, message);
        let ml_ok = self.ml.verify_with_context(&message, b"burrow", &ml);
        let ed_ok = self.ed.verify_strict(&message, &ed25519_dalek::Signature::from_bytes(ed)).is_ok();
        if ml_ok && ed_ok { Ok(()) } else { Err(CryptoError::Signature) }
    }
}

impl Serialize for VerifyingKey {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.to_tagged().serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for VerifyingKey {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Self::from_tagged(&Tagged::deserialize(deserializer)?).map_err(serde::de::Error::custom)
    }
}

/// A hybrid KEM key pair: X-Wing, ML-KEM-768 with X25519, from a 32-byte seed.
#[derive(Clone)]
pub struct KemSecret {
    suite: u16,
    key: Box<x_wing::DecapsulationKey>,
}

impl KemSecret {
    pub fn generate() -> Self {
        Self::from_seed(SUITE_1, &random()).expect("suite 1 is spoken")
    }

    pub fn from_seed(suite: u16, seed: &[u8; 32]) -> Result<Self, CryptoError> {
        accepted(suite)?;
        Ok(Self { suite, key: Box::new(x_wing::DecapsulationKey::from(*seed)) })
    }

    pub fn seed(&self) -> &[u8; 32] {
        self.key.as_bytes()
    }

    pub fn public(&self) -> KemPublic {
        KemPublic { suite: self.suite, key: Box::new(self.key.encapsulation_key().clone()) }
    }

    pub fn decapsulate(&self, ciphertext: &Tagged) -> Result<[u8; 32], CryptoError> {
        if ciphertext.suite != self.suite {
            return Err(CryptoError::Open);
        }
        let ciphertext = x_wing::Ciphertext::try_from(ciphertext.bytes.as_slice()).map_err(|_| CryptoError::Malformed)?;
        Ok(self.key.decapsulate(&ciphertext).into())
    }

    /// Opens what `KemPublic::seal` sealed to this key with the same `context`.
    pub fn open(&self, context: &str, sealed: &Sealed) -> Result<Vec<u8>, CryptoError> {
        let shared = self.decapsulate(&sealed.ciphertext)?;
        aead_open(&derive(self.suite, "seal", &[&shared, context.as_bytes()]), 0, context.as_bytes(), &sealed.body)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KemPublic {
    suite: u16,
    key: Box<x_wing::EncapsulationKey>,
}

/// Something sealed to one KEM key: the encapsulation and the encrypted body.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Sealed {
    pub ciphertext: Tagged,
    pub body: Vec<u8>,
}

impl KemPublic {
    pub fn suite(&self) -> u16 {
        self.suite
    }

    pub fn to_tagged(&self) -> Tagged {
        Tagged { suite: self.suite, bytes: self.key.to_bytes().to_vec() }
    }

    pub fn from_tagged(key: &Tagged) -> Result<Self, CryptoError> {
        accepted(key.suite)?;
        Ok(Self {
            suite: key.suite,
            key: Box::new(x_wing::EncapsulationKey::try_from(key.bytes.as_slice()).map_err(|_| CryptoError::Malformed)?),
        })
    }

    pub fn digest(&self) -> Digest {
        Digest::of(self.suite, "kem key", &self.to_tagged().bytes)
    }

    /// A fresh shared secret and its encapsulation, which only the holder of the secret key turns back into it.
    pub fn encapsulate(&self) -> (Tagged, [u8; 32]) {
        let (ciphertext, shared) = self.key.encapsulate_with_rng(&mut UnwrapErr(SysRng));
        (Tagged { suite: self.suite, bytes: ciphertext.to_vec() }, shared.into())
    }

    /// Seals `message` to this key. `context` names what it is and must match when it is opened.
    pub fn seal(&self, context: &str, message: &[u8]) -> Sealed {
        let (ciphertext, shared) = self.encapsulate();
        let body = aead_seal(&derive(self.suite, "seal", &[&shared, context.as_bytes()]), 0, context.as_bytes(), message);
        Sealed { ciphertext, body }
    }
}

impl Serialize for KemPublic {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.to_tagged().serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for KemPublic {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Self::from_tagged(&Tagged::deserialize(deserializer)?).map_err(serde::de::Error::custom)
    }
}

fn nonce(counter: u64) -> Nonce {
    let mut nonce = [0u8; 12];
    nonce[4..].copy_from_slice(&counter.to_be_bytes());
    nonce.into()
}

/// ChaCha20-Poly1305 under a key that never sees the same counter twice.
pub fn aead_seal(key: &[u8; 32], counter: u64, aad: &[u8], message: &[u8]) -> Vec<u8> {
    ChaCha20Poly1305::new(key.into()).encrypt(&nonce(counter), Payload { msg: message, aad }).expect("a message under 256 GiB")
}

pub fn aead_open(key: &[u8; 32], counter: u64, aad: &[u8], sealed: &[u8]) -> Result<Vec<u8>, CryptoError> {
    ChaCha20Poly1305::new(key.into()).decrypt(&nonce(counter), Payload { msg: sealed, aad }).map_err(|_| CryptoError::Open)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_signature_verifies_only_as_made() {
        let key = SigningKey::generate();
        let public = VerifyingKey::from_tagged(&key.public().to_tagged()).unwrap();
        let signature = key.sign("test", b"hello");
        assert_eq!(signature.bytes.len(), ML_DSA_SIGNATURE + ED25519_SIGNATURE);
        public.verify("test", b"hello", &signature).unwrap();
        assert_eq!(public.verify("test", b"hellO", &signature), Err(CryptoError::Signature));
        assert_eq!(public.verify("other", b"hello", &signature), Err(CryptoError::Signature));
        for half in [0, ML_DSA_SIGNATURE] {
            let mut broken = signature.clone();
            broken.bytes[half + 10] ^= 1;
            assert!(public.verify("test", b"hello", &broken).is_err(), "both halves must verify");
        }
        assert_eq!(SigningKey::generate().public().verify("test", b"hello", &signature), Err(CryptoError::Signature));
    }

    #[test]
    fn a_seed_makes_the_same_keys() {
        let seed = [7; 32];
        assert_eq!(SigningKey::from_seed(SUITE_1, &seed).unwrap().public(), SigningKey::from_seed(SUITE_1, &seed).unwrap().public());
        assert_eq!(KemSecret::from_seed(SUITE_1, &seed).unwrap().public(), KemSecret::from_seed(SUITE_1, &seed).unwrap().public());
        assert_eq!(SigningKey::from_seed(0, &seed).err(), Some(CryptoError::Suite(0)));
    }

    #[test]
    fn sealed_opens_only_for_its_key_and_context() {
        let secret = KemSecret::generate();
        let sealed = secret.public().seal("letter", b"meet at eight");
        assert_eq!(secret.open("letter", &sealed).unwrap(), b"meet at eight");
        assert_eq!(secret.open("post", &sealed), Err(CryptoError::Open));
        assert_eq!(KemSecret::generate().open("letter", &sealed), Err(CryptoError::Open));
    }

    #[test]
    fn the_best_common_suite_wins() {
        assert_eq!(choose(&[9, SUITE_1]), Some(SUITE_1));
        assert_eq!(choose(&[0, 9]), None);
    }

    fn bytes(value: &serde_json::Value) -> Vec<u8> {
        hex::decode(value.as_str().unwrap()).unwrap()
    }

    #[test]
    fn x_wing_matches_its_test_vectors() {
        let vectors: Vec<serde_json::Value> = serde_json::from_str(include_str!("../tests/vectors/x-wing.json")).unwrap();
        for vector in vectors {
            let secret = KemSecret::from_seed(SUITE_1, &bytes(&vector["sk"]).try_into().unwrap()).unwrap();
            assert_eq!(secret.public().to_tagged().bytes, bytes(&vector["pk"]));
            let ciphertext = Tagged { suite: SUITE_1, bytes: bytes(&vector["ct"]) };
            assert_eq!(secret.decapsulate(&ciphertext).unwrap().to_vec(), bytes(&vector["ss"]));
        }
    }

    #[test]
    fn ml_dsa_matches_its_example_key() {
        let vector: serde_json::Value = serde_json::from_str(include_str!("../tests/vectors/ml-dsa-65.json")).unwrap();
        let seed: [u8; 32] = bytes(&vector["seed"]).try_into().unwrap();
        let key = ml_dsa::ExpandedSigningKey::<MlDsa65>::from_seed(&seed.into());
        assert_eq!(key.verifying_key().encode().to_vec(), bytes(&vector["public"]));
    }

    #[test]
    fn suite_1_data_keeps_reading() {
        let vector: serde_json::Value = serde_json::from_str(include_str!("../tests/vectors/suite-1.json")).unwrap();
        let seed: [u8; 32] = bytes(&vector["seed"]).try_into().unwrap();
        let (context, message) = (vector["context"].as_str().unwrap(), bytes(&vector["message"]));
        let signing = SigningKey::from_seed(SUITE_1, &seed).unwrap().public();
        let kem = KemSecret::from_seed(SUITE_1, &seed).unwrap();
        assert_eq!(signing.digest().bytes.to_vec(), bytes(&vector["verifying_key_digest"]));
        assert_eq!(kem.public().digest().bytes.to_vec(), bytes(&vector["kem_key_digest"]));
        let sealed: Sealed = postcard::from_bytes(&bytes(&vector["sealed"])).unwrap();
        assert_eq!(kem.open(context, &sealed).unwrap(), message);
        let signature: Tagged = postcard::from_bytes(&bytes(&vector["signature"])).unwrap();
        signing.verify(context, &message, &signature).unwrap();
    }
}
