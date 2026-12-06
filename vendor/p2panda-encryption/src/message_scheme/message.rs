// SPDX-License-Identifier: MIT OR Apache-2.0

use subtle::ConstantTimeEq;

use crate::crypto::aead::{AeadError, aead_decrypt, aead_encrypt};
use crate::message_scheme::ratchet::RatchetKeyMaterial;

const COMMITMENT_SIZE: usize = 32;

fn commitment(key: &[u8], nonce: &[u8]) -> [u8; COMMITMENT_SIZE] {
    burrow_suite::derive(burrow_suite::SUITE_1, "group key commitment", &[key, nonce])
}

/// Encrypt an application message with its ratchet key. The ciphertext starts with a commitment
/// to the key and nonce, which is also the associated data, so it opens to one plaintext only.
pub fn encrypt_message(
    plaintext: &[u8],
    ratchet_secrets: RatchetKeyMaterial,
) -> Result<Vec<u8>, AeadError> {
    let (key, nonce) = ratchet_secrets;
    let committed = commitment(key.as_bytes(), &nonce);
    let ciphertext = aead_encrypt(key.as_bytes(), plaintext, nonce, Some(&committed))?;
    Ok([committed.as_slice(), &ciphertext].concat())
}

/// Decrypt an application message, refusing it unless it commits to this key and nonce.
pub fn decrypt_message(
    ciphertext: &[u8],
    ratchet_secrets: RatchetKeyMaterial,
) -> Result<Vec<u8>, AeadError> {
    let (key, nonce) = ratchet_secrets;
    let (committed, body) = ciphertext
        .split_at_checked(COMMITMENT_SIZE)
        .ok_or(AeadError::Decrypt(chacha20poly1305::Error))?;
    if !bool::from(committed.ct_eq(&commitment(key.as_bytes(), &nonce))) {
        return Err(AeadError::Decrypt(chacha20poly1305::Error));
    }
    let plaintext = aead_decrypt(key.as_bytes(), body, nonce, Some(committed))?;
    Ok(plaintext)
}

#[cfg(test)]
mod tests {
    use crate::Rng;
    use crate::crypto::Secret;
    use crate::message_scheme::{DecryptionRatchet, MESSAGE_KEY_SIZE, RatchetSecret};

    use super::{decrypt_message, encrypt_message};

    #[test]
    fn message_ratcheting() {
        let rng = Rng::from_seed([1; 32]);

        let update_secret = Secret::from_bytes(rng.random_array::<MESSAGE_KEY_SIZE>().unwrap());

        let ooo_tolerance = 4;
        let max_forward = 10;

        let alice = RatchetSecret::init(update_secret.clone());
        let bob = DecryptionRatchet::init(update_secret);

        let (alice, generation_0, alice_secret_0) = RatchetSecret::ratchet_forward(alice).unwrap();
        let message_0 = encrypt_message(b"I scream, you scream!", alice_secret_0).unwrap();

        let (bob, bob_secret_0) =
            DecryptionRatchet::secret_for_decryption(bob, generation_0, max_forward, ooo_tolerance)
                .unwrap();
        let receive_0 = decrypt_message(&message_0, bob_secret_0).unwrap();
        assert_eq!(receive_0, b"I scream, you scream!");

        let (_alice, generation_1, alice_secret_1) = RatchetSecret::ratchet_forward(alice).unwrap();
        let message_1 = encrypt_message(b"We all scream for ice-cream!", alice_secret_1).unwrap();

        let (_bob, bob_secret_1) =
            DecryptionRatchet::secret_for_decryption(bob, generation_1, max_forward, ooo_tolerance)
                .unwrap();
        let receive_1 = decrypt_message(&message_1, bob_secret_1).unwrap();
        assert_eq!(receive_1, b"We all scream for ice-cream!");
    }

    #[test]
    fn a_message_opens_only_under_the_key_it_commits_to() {
        let rng = Rng::from_seed([2; 32]);
        let secret = Secret::from_bytes(rng.random_array::<MESSAGE_KEY_SIZE>().unwrap());
        let (_, _, key) = RatchetSecret::ratchet_forward(RatchetSecret::init(secret)).unwrap();
        let other = Secret::from_bytes(rng.random_array::<MESSAGE_KEY_SIZE>().unwrap());
        let (_, _, other_key) = RatchetSecret::ratchet_forward(RatchetSecret::init(other)).unwrap();
        let mut message = encrypt_message(b"one plaintext", key.clone()).unwrap();
        assert_eq!(
            decrypt_message(&message, key.clone()).unwrap(),
            b"one plaintext"
        );
        assert!(decrypt_message(&message, other_key).is_err());
        message[0] ^= 1;
        assert!(decrypt_message(&message, key).is_err());
    }
}
