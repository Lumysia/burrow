// SPDX-License-Identifier: MIT OR Apache-2.0

use burrow_suite::{SUITE_1, Tagged, aead_open, aead_seal, derive};
use serde::{Deserialize, Serialize};
use thiserror::Error;

use crate::crypto::keys::{PublicKey, SecretKey};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SealedCiphertext {
    #[serde(with = "serde_bytes")]
    pub kem_output: Vec<u8>,

    #[serde(with = "serde_bytes")]
    pub ciphertext: Vec<u8>,
}

fn key(shared: &[u8; 32], encapsulation: &[u8], recipient: &PublicKey, info: &[u8]) -> [u8; 32] {
    derive(
        SUITE_1,
        "p2panda seal",
        &[shared, encapsulation, &recipient.to_bytes(), info],
    )
}

pub fn seal(
    verifying_key: &PublicKey,
    info: Option<&[u8]>,
    aad: Option<&[u8]>,
    plaintext: &[u8],
) -> Result<SealedCiphertext, SealError> {
    let (encapsulation, shared) = verifying_key.kem().encapsulate();
    let key = key(
        &shared,
        &encapsulation.bytes,
        verifying_key,
        info.unwrap_or_default(),
    );
    let ciphertext = aead_seal(&key, 0, aad.unwrap_or_default(), plaintext);
    Ok(SealedCiphertext {
        kem_output: encapsulation.bytes,
        ciphertext,
    })
}

pub fn open(
    input: &SealedCiphertext,
    secret_key: &SecretKey,
    info: Option<&[u8]>,
    aad: Option<&[u8]>,
) -> Result<Vec<u8>, SealError> {
    let encapsulation = Tagged {
        suite: SUITE_1,
        bytes: input.kem_output.clone(),
    };
    let shared = secret_key
        .kem()
        .decapsulate(&encapsulation)
        .map_err(|_| SealError::Decryption)?;
    let recipient = secret_key
        .verifying_key()
        .map_err(|_| SealError::Decryption)?;
    let key = key(
        &shared,
        &input.kem_output,
        &recipient,
        info.unwrap_or_default(),
    );
    aead_open(&key, 0, aad.unwrap_or_default(), &input.ciphertext)
        .map_err(|_| SealError::Decryption)
}

#[derive(Debug, Error)]
pub enum SealError {
    #[error("could not seal")]
    Encryption,

    #[error("could not open")]
    Decryption,
}

#[cfg(test)]
mod tests {
    use crate::crypto::Rng;
    use crate::crypto::keys::SecretKey;

    use super::{SealError, open, seal};

    #[test]
    fn a_sealed_payload_opens_only_with_its_key_info_and_aad() {
        let rng = Rng::from_seed([1; 32]);
        let secret_key = SecretKey::from_bytes(rng.random_array().unwrap());
        let public_key = secret_key.verifying_key().unwrap();
        let sealed = seal(&public_key, Some(b"info"), Some(b"aad"), b"secret").unwrap();
        assert_eq!(
            open(&sealed, &secret_key, Some(b"info"), Some(b"aad")).unwrap(),
            b"secret"
        );
        assert!(matches!(
            open(&sealed, &secret_key, Some(b"other"), Some(b"aad")),
            Err(SealError::Decryption)
        ));
        assert!(matches!(
            open(&sealed, &secret_key, Some(b"info"), Some(b"other")),
            Err(SealError::Decryption)
        ));
        let other = SecretKey::from_bytes(rng.random_array().unwrap());
        assert!(matches!(
            open(&sealed, &other, Some(b"info"), Some(b"aad")),
            Err(SealError::Decryption)
        ));
    }
}
