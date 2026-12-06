use serde::{Deserialize, Serialize};

use crate::suite::{CryptoError, SUITE_1, aead_open, aead_seal, derive, random};

pub const MAX_ATTACHMENT: u64 = 64 * 1024 * 1024;
pub const MAX_ATTACHMENTS: usize = 16;
const CHUNK: usize = 64 * 1024;
const TAG: usize = 16;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct Attachment {
    pub hash: Vec<u8>,
    pub key: Vec<u8>,
    pub size: u64,
    pub name: String,
    pub mime: String,
}

fn chunk_key(key: &[u8; 32]) -> [u8; 32] {
    derive(SUITE_1, "attachment chunk", &[key])
}

fn aad(last: bool) -> [u8; 1] {
    [u8::from(last)]
}

pub(crate) fn seal(bytes: &[u8]) -> Result<([u8; 32], Vec<u8>), CryptoError> {
    if bytes.len() as u64 > MAX_ATTACHMENT {
        return Err(CryptoError::Malformed);
    }
    let key = random::<32>();
    let sealing = chunk_key(&key);
    let count = bytes.len().div_ceil(CHUNK).max(1);
    let mut sealed = Vec::with_capacity(bytes.len() + count * TAG);
    for index in 0..count {
        let part = &bytes[(index * CHUNK).min(bytes.len())..((index + 1) * CHUNK).min(bytes.len())];
        sealed.extend(aead_seal(&sealing, index as u64, &aad(index + 1 == count), part));
    }
    Ok((key, sealed))
}

pub(crate) fn open(key: &[u8; 32], sealed: &[u8]) -> Result<Vec<u8>, CryptoError> {
    let opening = chunk_key(key);
    let parts: Vec<&[u8]> = sealed.chunks(CHUNK + TAG).collect();
    if parts.is_empty() {
        return Err(CryptoError::Open);
    }
    let mut bytes = Vec::with_capacity(sealed.len());
    for (index, part) in parts.iter().enumerate() {
        bytes.extend(aead_open(&opening, index as u64, &aad(index + 1 == parts.len()), part)?);
    }
    Ok(bytes)
}

impl Attachment {
    pub(crate) fn key(&self) -> Result<[u8; 32], CryptoError> {
        <[u8; 32]>::try_from(self.key.as_slice()).map_err(|_| CryptoError::Malformed)
    }

    pub(crate) fn hash(&self) -> Result<iroh_blobs::Hash, CryptoError> {
        let bytes = <[u8; 32]>::try_from(self.hash.as_slice()).map_err(|_| CryptoError::Malformed)?;
        Ok(iroh_blobs::Hash::from_bytes(bytes))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sealed_attachments_open_whole_and_not_cut() {
        for size in [0, 1, CHUNK - 1, CHUNK, CHUNK + 1, 3 * CHUNK + 5] {
            let bytes: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
            let (key, sealed) = seal(&bytes).unwrap();
            assert_eq!(open(&key, &sealed).unwrap(), bytes, "size {size}");
            if size > CHUNK {
                assert!(open(&key, &sealed[..CHUNK + TAG]).is_err(), "a cut after a whole chunk is caught");
            }
            assert!(open(&random::<32>(), &sealed).is_err());
        }
    }
}
