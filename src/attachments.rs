use std::io;

use bytes::Bytes;
use futures_lite::Stream;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::suite::{CryptoError, SUITE_1, aead_open, aead_seal, derive};

pub const MAX_ATTACHMENTS: usize = 16;
const CHUNK: u64 = 64 * 1024;
const TAG: u64 = 16;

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

fn chunks(size: u64) -> u64 {
    size.div_ceil(CHUNK).max(1)
}

fn plain_len(size: u64, index: u64) -> u64 {
    if index + 1 == chunks(size) { size - index * CHUNK } else { CHUNK }
}

pub(crate) fn sealed_size(size: u64) -> Option<u64> {
    size.checked_add(chunks(size).checked_mul(TAG)?)
}

pub(crate) fn seal_stream<R>(reader: R, size: u64, key: [u8; 32]) -> impl Stream<Item = io::Result<Bytes>> + Send + 'static
where
    R: AsyncRead + Unpin + Send + 'static,
{
    let (count, sealing) = (chunks(size), chunk_key(&key));
    futures_lite::stream::unfold((reader, 0u64), move |(mut reader, index)| async move {
        if index >= count {
            return None;
        }
        let mut part = vec![0u8; plain_len(size, index) as usize];
        let sealed = match reader.read_exact(&mut part).await {
            Ok(_) => Ok(Bytes::from(aead_seal(&sealing, index, &aad(index + 1 == count), &part))),
            Err(error) => Err(error),
        };
        let next = if sealed.is_ok() { index + 1 } else { count };
        Some((sealed, (reader, next)))
    })
}

pub(crate) async fn open_into<R, W>(
    mut reader: R,
    writer: &mut W,
    key: &[u8; 32],
    size: u64,
    progress: &(dyn Fn(u64) + Send + Sync),
) -> io::Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let (count, opening) = (chunks(size), chunk_key(key));
    let mut done = 0;
    for index in 0..count {
        let mut part = vec![0u8; (plain_len(size, index) + TAG) as usize];
        reader.read_exact(&mut part).await?;
        let plain = aead_open(&opening, index, &aad(index + 1 == count), &part)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "the attachment does not open"))?;
        writer.write_all(&plain).await?;
        done += plain.len() as u64;
        progress(done);
    }
    if reader.read(&mut [0u8; 1]).await? != 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "the attachment is longer than it was sent as"));
    }
    writer.flush().await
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

const UNKNOWN: &str = "application/octet-stream";
pub(crate) const SNIFF: usize = 8192;

pub fn guess_mime(given: &str, head: &[u8], name: &str) -> String {
    if !given.is_empty() && given != UNKNOWN {
        return given.to_owned();
    }
    infer::get(head)
        .map(|kind| kind.mime_type().to_owned())
        .or_else(|| mime_guess::from_path(name).first().map(|mime| mime.essence_str().to_owned()))
        .unwrap_or_else(|| UNKNOWN.to_owned())
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_missing_mime_is_guessed_from_the_bytes_then_the_name() {
        let jpeg = [0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, b'J', b'F', b'I', b'F'];
        assert_eq!(guess_mime("", &jpeg, "x.bin"), "image/jpeg");
        assert_eq!(guess_mime("application/octet-stream", b"\x89PNG\r\n\x1a\n", "x"), "image/png");
        assert_eq!(guess_mime("", b"plain words", "notes.txt"), "text/plain");
        assert_eq!(guess_mime("", b"???", "noname"), "application/octet-stream");
        assert_eq!(guess_mime("video/mp4", &jpeg, "x.jpg"), "video/mp4", "a given type stays");
    }

    use super::*;
    use crate::suite::random;
    use futures_lite::StreamExt;

    async fn sealed(bytes: &[u8], key: [u8; 32]) -> Vec<u8> {
        let parts: Vec<Bytes> = seal_stream(io::Cursor::new(bytes.to_vec()), bytes.len() as u64, key).try_collect().await.unwrap();
        parts.concat()
    }

    async fn opened(sealed: &[u8], key: &[u8; 32], size: u64) -> io::Result<Vec<u8>> {
        let mut out = Vec::new();
        open_into(sealed, &mut out, key, size, &|_| {}).await?;
        Ok(out)
    }

    #[tokio::test]
    async fn streamed_attachments_open_whole_and_not_cut() {
        let chunk = CHUNK as usize;
        for size in [0, 1, chunk - 1, chunk, chunk + 1, 3 * chunk + 5] {
            let bytes: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
            let key = random::<32>();
            let sealed = sealed(&bytes, key).await;
            assert_eq!(Some(sealed.len() as u64), sealed_size(size as u64));
            assert_eq!(opened(&sealed, &key, size as u64).await.unwrap(), bytes, "size {size}");
            if size > chunk {
                assert!(opened(&sealed[..chunk + TAG as usize], &key, size as u64).await.is_err(), "a cut is caught");
                assert!(opened(&sealed[..chunk + TAG as usize], &key, chunk as u64).await.is_err(), "a first chunk is not a last one");
            }
            assert!(opened(&sealed, &random::<32>(), size as u64).await.is_err());
            assert_eq!(sealed_size(u64::MAX), None);
            let mut longer = sealed.clone();
            longer.push(0);
            assert!(opened(&longer, &key, size as u64).await.is_err());
        }
    }
}
