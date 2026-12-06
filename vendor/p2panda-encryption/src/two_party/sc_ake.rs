// SPDX-License-Identifier: MIT OR Apache-2.0

use burrow_suite::{SUITE_1, Tagged, aead_open, aead_seal, derive};
use serde::{Deserialize, Serialize};
use thiserror::Error;

use crate::crypto::Rng;
use crate::crypto::x25519::{PublicKey, SecretKey, X25519Error};
use crate::key_bundle::{KeyBundleError, OneTimePreKeyId, PreKeyId};
use crate::traits::KeyBundle;

const SIGNATURE: &str = "burrow sc-ake";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScAkeCiphertext {
    pub identity_key: PublicKey,

    pub onetime_prekey_id: Option<OneTimePreKeyId>,

    pub prekey_id: PreKeyId,

    #[serde(with = "serde_bytes")]
    pub encapsulation: Vec<u8>,

    #[serde(with = "serde_bytes")]
    pub prekey_encapsulation: Vec<u8>,

    #[serde(with = "serde_bytes")]
    pub signature: Vec<u8>,

    #[serde(with = "serde_bytes")]
    pub ciphertext: Vec<u8>,
}

fn part(bytes: &[u8]) -> Vec<u8> {
    [&(bytes.len() as u32).to_be_bytes()[..], bytes].concat()
}

fn session_id(
    receiver: &PublicKey,
    sender: &PublicKey,
    prekey: &PublicKey,
    encapsulation: &[u8],
    prekey_encapsulation: &[u8],
) -> Vec<u8> {
    [
        part(receiver.as_bytes()),
        part(sender.as_bytes()),
        part(&receiver.to_bytes()),
        part(&sender.to_bytes()),
        part(&prekey.to_bytes()),
        part(encapsulation),
        part(prekey_encapsulation),
    ]
    .concat()
}

fn extract(shared: &[u8; 32], encapsulation: &[u8], recipient: &PublicKey) -> [u8; 32] {
    derive(
        SUITE_1,
        "burrow sc-ake ext",
        &[shared, encapsulation, &recipient.to_bytes()],
    )
}

fn expand(key: &[u8; 32], sid: &[u8], length: usize) -> Vec<u8> {
    let mut out = vec![0u8; length];
    let mut hasher = blake3::Hasher::new_keyed(key);
    hasher.update(b"burrow sc-ake prf");
    hasher.update(sid);
    hasher.finalize_xof().fill(&mut out);
    out
}

fn pad(k1: &[u8; 32], k2: &[u8; 32], sid: &[u8], signature_length: usize) -> ([u8; 32], Vec<u8>) {
    let length = 32 + signature_length;
    let mixed: Vec<u8> = expand(k1, sid, length)
        .iter()
        .zip(expand(k2, sid, length))
        .map(|(a, b)| a ^ b)
        .collect();
    let (key, mask) = mixed.split_at(32);
    (key.try_into().expect("32 bytes"), mask.to_vec())
}

fn xor(a: &[u8], b: &[u8]) -> Vec<u8> {
    a.iter().zip(b).map(|(x, y)| x ^ y).collect()
}

pub fn sc_ake_encrypt<KB: KeyBundle>(
    plaintext: &[u8],
    our_identity_secret: &SecretKey,
    their_prekey_bundle: &KB,
    _rng: &Rng,
) -> Result<ScAkeCiphertext, ScAkeError> {
    their_prekey_bundle.verify()?;
    let our_identity_key = our_identity_secret.verifying_key()?;
    let their_identity_key = their_prekey_bundle.identity_key();
    let prekey = their_prekey_bundle
        .onetime_prekey()
        .unwrap_or(their_prekey_bundle.signed_prekey());

    let (encapsulation, shared) = their_identity_key.kem().encapsulate();
    let (prekey_encapsulation, prekey_shared) = prekey.kem().encapsulate();
    let sid = session_id(
        their_identity_key,
        &our_identity_key,
        prekey,
        &encapsulation.bytes,
        &prekey_encapsulation.bytes,
    );

    let k1 = extract(&shared, &encapsulation.bytes, their_identity_key);
    let k2 = extract(&prekey_shared, &prekey_encapsulation.bytes, prekey);
    let signature = our_identity_secret.signing().sign(SIGNATURE, &sid).bytes;
    let (key, mask) = pad(&k1, &k2, &sid, signature.len());

    Ok(ScAkeCiphertext {
        identity_key: our_identity_key,
        onetime_prekey_id: their_prekey_bundle.onetime_prekey_id(),
        prekey_id: their_prekey_bundle.signed_prekey().clone(),
        encapsulation: encapsulation.bytes,
        prekey_encapsulation: prekey_encapsulation.bytes,
        signature: xor(&signature, &mask),
        ciphertext: aead_seal(&key, 0, &sid, plaintext),
    })
}

pub fn sc_ake_decrypt(
    their_ciphertext: &ScAkeCiphertext,
    our_identity_secret: &SecretKey,
    our_prekey_secret: &SecretKey,
    our_onetime_secret: Option<&SecretKey>,
) -> Result<Vec<u8>, ScAkeError> {
    let our_identity_key = our_identity_secret.verifying_key()?;
    let prekey_secret = our_onetime_secret.unwrap_or(our_prekey_secret);
    let prekey = prekey_secret.verifying_key()?;
    let tagged = |bytes: &[u8]| Tagged {
        suite: SUITE_1,
        bytes: bytes.to_vec(),
    };

    let shared = our_identity_secret
        .kem()
        .decapsulate(&tagged(&their_ciphertext.encapsulation))
        .map_err(|_| ScAkeError::Decapsulation)?;
    let prekey_shared = prekey_secret
        .kem()
        .decapsulate(&tagged(&their_ciphertext.prekey_encapsulation))
        .map_err(|_| ScAkeError::Decapsulation)?;
    let sid = session_id(
        &our_identity_key,
        &their_ciphertext.identity_key,
        &prekey,
        &their_ciphertext.encapsulation,
        &their_ciphertext.prekey_encapsulation,
    );

    let k1 = extract(&shared, &their_ciphertext.encapsulation, &our_identity_key);
    let k2 = extract(
        &prekey_shared,
        &their_ciphertext.prekey_encapsulation,
        &prekey,
    );
    let (key, mask) = pad(&k1, &k2, &sid, their_ciphertext.signature.len());
    let signature = xor(&their_ciphertext.signature, &mask);
    their_ciphertext
        .identity_key
        .signing()
        .verify(SIGNATURE, &sid, &tagged(&signature))
        .map_err(|_| ScAkeError::Authentication)?;

    aead_open(&key, 0, &sid, &their_ciphertext.ciphertext).map_err(|_| ScAkeError::Decryption)
}

#[derive(Debug, Error)]
pub enum ScAkeError {
    #[error(transparent)]
    KeyBundle(#[from] KeyBundleError),

    #[error(transparent)]
    Key(#[from] X25519Error),

    #[error("an encapsulation did not open")]
    Decapsulation,

    #[error("the sender's signature on the session does not verify")]
    Authentication,

    #[error("the payload did not open")]
    Decryption,
}

#[cfg(test)]
mod tests {
    use crate::crypto::Rng;
    use crate::crypto::x25519::SecretKey;
    use crate::key_bundle::{Lifetime, LongTermKeyBundle, OneTimeKeyBundle, OneTimePreKey, PreKey};

    use super::{ScAkeError, sc_ake_decrypt, sc_ake_encrypt};

    #[test]
    fn both_sides_agree_with_and_without_a_onetime_prekey() {
        let rng = Rng::from_seed([1; 32]);
        let alice = SecretKey::from_bytes(rng.random_array().unwrap());
        let bob = SecretKey::from_bytes(rng.random_array().unwrap());
        let prekey_secret = SecretKey::from_bytes(rng.random_array().unwrap());
        let prekey = PreKey::new(prekey_secret.verifying_key().unwrap(), Lifetime::default());
        let signature = prekey.sign(&bob, &rng).unwrap();

        let long_term = LongTermKeyBundle::new(
            bob.verifying_key().unwrap(),
            prekey.clone(),
            signature.clone(),
        );
        let sent = sc_ake_encrypt(b"hello", &alice, &long_term, &rng).unwrap();
        assert_eq!(
            sc_ake_decrypt(&sent, &bob, &prekey_secret, None).unwrap(),
            b"hello"
        );

        let onetime_secret = SecretKey::from_bytes(rng.random_array().unwrap());
        let onetime = OneTimePreKey::new(onetime_secret.verifying_key().unwrap(), 7);
        let bundle = OneTimeKeyBundle::new(
            bob.verifying_key().unwrap(),
            prekey,
            signature,
            Some(onetime),
        );
        let sent = sc_ake_encrypt(b"hi", &alice, &bundle, &rng).unwrap();
        assert_eq!(sent.onetime_prekey_id, Some(7));
        assert_eq!(
            sc_ake_decrypt(&sent, &bob, &prekey_secret, Some(&onetime_secret)).unwrap(),
            b"hi"
        );
        assert!(
            sc_ake_decrypt(&sent, &bob, &prekey_secret, None).is_err(),
            "the one-time prekey is needed"
        );
    }

    #[test]
    fn a_changed_sender_or_signature_is_refused() {
        let rng = Rng::from_seed([2; 32]);
        let alice = SecretKey::from_bytes(rng.random_array().unwrap());
        let bob = SecretKey::from_bytes(rng.random_array().unwrap());
        let mallory = SecretKey::from_bytes(rng.random_array().unwrap());
        let prekey_secret = SecretKey::from_bytes(rng.random_array().unwrap());
        let prekey = PreKey::new(prekey_secret.verifying_key().unwrap(), Lifetime::default());
        let signature = prekey.sign(&bob, &rng).unwrap();
        let bundle = LongTermKeyBundle::new(bob.verifying_key().unwrap(), prekey, signature);

        let mut sent = sc_ake_encrypt(b"hello", &alice, &bundle, &rng).unwrap();
        sent.identity_key = mallory.verifying_key().unwrap();
        assert!(matches!(
            sc_ake_decrypt(&sent, &bob, &prekey_secret, None),
            Err(ScAkeError::Authentication)
        ));

        let mut sent = sc_ake_encrypt(b"hello", &alice, &bundle, &rng).unwrap();
        sent.signature[0] ^= 1;
        assert!(matches!(
            sc_ake_decrypt(&sent, &bob, &prekey_secret, None),
            Err(ScAkeError::Authentication)
        ));
    }
}
