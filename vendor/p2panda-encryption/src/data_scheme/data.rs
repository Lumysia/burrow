// SPDX-License-Identifier: MIT OR Apache-2.0

use subtle::ConstantTimeEq;

use crate::crypto::xchacha20::{XAeadError, XAeadNonce, x_aead_decrypt, x_aead_encrypt};
use crate::data_scheme::group_secret::GroupSecret;

const COMMITMENT_SIZE: usize = 32;

fn commitment(secret: &[u8], nonce: &[u8]) -> [u8; COMMITMENT_SIZE] {
    burrow_suite::derive(
        burrow_suite::SUITE_1,
        "group data commitment",
        &[secret, nonce],
    )
}

/// Encrypt data with a group secret. The ciphertext starts with a commitment to the secret and
/// nonce, which is also the associated data, so it opens to one plaintext only.
pub fn encrypt_data(
    plaintext: &[u8],
    group_secret: &GroupSecret,
    nonce: XAeadNonce,
) -> Result<Vec<u8>, XAeadError> {
    let committed = commitment(group_secret.as_bytes(), &nonce);
    let ciphertext = x_aead_encrypt(group_secret.as_bytes(), plaintext, nonce, Some(&committed))?;
    Ok([committed.as_slice(), &ciphertext].concat())
}

/// Decrypt data, refusing it unless it commits to this secret and nonce.
pub fn decrypt_data(
    ciphertext: &[u8],
    group_secret: &GroupSecret,
    nonce: XAeadNonce,
) -> Result<Vec<u8>, XAeadError> {
    let refused = || XAeadError::Decrypt(chacha20poly1305::Error);
    let (committed, body) = ciphertext
        .split_at_checked(COMMITMENT_SIZE)
        .ok_or_else(refused)?;
    if !bool::from(committed.ct_eq(&commitment(group_secret.as_bytes(), &nonce))) {
        return Err(refused());
    }
    let plaintext = x_aead_decrypt(group_secret.as_bytes(), body, nonce, Some(committed))?;
    Ok(plaintext)
}

#[cfg(test)]
mod tests {
    use crate::Rng;
    use crate::crypto::xchacha20::XAeadNonce;
    use crate::data_scheme::GroupSecret;

    use super::{decrypt_data, encrypt_data};

    #[test]
    fn encrypt_decrypt() {
        let rng = Rng::from_seed([1; 32]);

        let group_secret = GroupSecret::from_rng(&rng).unwrap();
        let nonce: XAeadNonce = rng.random_array().unwrap();

        let message = encrypt_data(b"Service! Service!", &group_secret, nonce).unwrap();
        let receive = decrypt_data(&message, &group_secret, nonce).unwrap();
        assert_eq!(receive, b"Service! Service!");
    }

    #[test]
    fn data_opens_only_under_the_secret_it_commits_to() {
        let rng = Rng::from_seed([2; 32]);
        let group_secret = GroupSecret::from_rng(&rng).unwrap();
        let other = GroupSecret::from_rng(&rng).unwrap();
        let nonce: XAeadNonce = rng.random_array().unwrap();
        let mut message = encrypt_data(b"one plaintext", &group_secret, nonce).unwrap();
        assert!(decrypt_data(&message, &other, nonce).is_err());
        message[0] ^= 1;
        assert!(decrypt_data(&message, &group_secret, nonce).is_err());
    }
}
