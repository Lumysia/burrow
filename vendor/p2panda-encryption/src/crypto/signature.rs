// SPDX-License-Identifier: MIT OR Apache-2.0

use burrow_suite::{SUITE_1, Tagged};
use serde::{Deserialize, Serialize};
use thiserror::Error;

use crate::crypto::keys::{PublicKey, SecretKey};
use crate::{Rng, RngError};

const CONTEXT: &str = "p2panda signature";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Signature(#[serde(with = "serde_bytes")] Vec<u8>);

impl Signature {
    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }

    pub fn to_hex(&self) -> String {
        hex::encode(&self.0)
    }
}

pub fn sign(bytes: &[u8], secret_key: &SecretKey, _rng: &Rng) -> Result<Signature, SignatureError> {
    Ok(Signature(secret_key.signing().sign(CONTEXT, bytes).bytes))
}

pub fn verify(
    bytes: &[u8],
    their_verifying_key: &PublicKey,
    signature: &Signature,
) -> Result<(), SignatureError> {
    let tagged = Tagged {
        suite: SUITE_1,
        bytes: signature.0.clone(),
    };
    their_verifying_key
        .signing()
        .verify(CONTEXT, bytes, &tagged)
        .map_err(|_| SignatureError::VerificationFailed)
}

#[derive(Debug, Error)]
pub enum SignatureError {
    #[error(transparent)]
    Rng(#[from] RngError),

    #[error("invalid public key or signature")]
    InvalidArgument,

    #[error("signature does not match public key and bytes")]
    VerificationFailed,
}

#[cfg(test)]
mod tests {
    use crate::crypto::Rng;
    use crate::crypto::keys::SecretKey;

    use super::{SignatureError, sign, verify};

    #[test]
    fn a_signature_verifies_only_for_its_key_and_bytes() {
        let rng = Rng::from_seed([1; 32]);
        let secret_key = SecretKey::from_bytes(rng.random_array().unwrap());
        let public_key = secret_key.verifying_key().unwrap();
        let signature = sign(b"prekey", &secret_key, &rng).unwrap();
        assert!(verify(b"prekey", &public_key, &signature).is_ok());
        assert!(matches!(
            verify(b"other", &public_key, &signature),
            Err(SignatureError::VerificationFailed)
        ));
        let other = SecretKey::from_bytes(rng.random_array().unwrap())
            .verifying_key()
            .unwrap();
        assert!(matches!(
            verify(b"prekey", &other, &signature),
            Err(SignatureError::VerificationFailed)
        ));
    }
}
