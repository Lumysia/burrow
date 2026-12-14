use std::sync::Arc;

use iroh::{
    TransportAddr,
    endpoint::{ConnectionError, PathEventStream, ReadExactError, RecvStream, SendStream, VarInt},
};
use n0_future::StreamExt;
use tokio::sync::Mutex;

use crate::ShimError;
use crate::byte_string::Bytes;

#[derive(uniffi::Record, Clone, Debug)]
pub struct PathInfo {
    pub relay: Option<String>,
    pub address: String,
    pub selected: bool,
    pub rtt_micros: u64,
}

#[derive(uniffi::Object)]
pub struct Connection {
    inner: iroh::endpoint::Connection,
    path_events: Mutex<PathEventStream>,
}

impl Connection {
    pub(crate) fn new(inner: iroh::endpoint::Connection) -> Self {
        let path_events = Mutex::new(inner.path_events());
        Self { inner, path_events }
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl Connection {
    pub fn remote_id(&self) -> Vec<u8> {
        self.inner.remote_id().as_bytes().to_vec()
    }

    pub async fn open(&self) -> Result<Arc<MessageStream>, ShimError> {
        let (send, recv) = self.inner.open_bi().await.map_err(ShimError::closed)?;
        Ok(Arc::new(MessageStream::new(send, recv)))
    }

    pub async fn accept(&self) -> Option<Arc<MessageStream>> {
        let (send, recv) = self.inner.accept_bi().await.ok()?;
        Some(Arc::new(MessageStream::new(send, recv)))
    }

    pub fn send_datagram(&self, datagram: Vec<u8>) -> Result<(), ShimError> {
        self.inner.send_datagram(datagram.into()).map_err(ShimError::closed)
    }

    pub async fn receive_datagram(&self) -> Option<Vec<u8>> {
        self.inner.read_datagram().await.ok().map(|bytes| bytes.to_vec())
    }

    pub fn max_datagram_size(&self) -> Option<u64> {
        self.inner.max_datagram_size().map(|size| size as u64)
    }

    pub fn keying_material(&self, label: Vec<u8>, context: Vec<u8>, length: u32) -> Result<Vec<u8>, ShimError> {
        let mut out = vec![0; length as usize];
        self.inner.export_keying_material(&mut out, &label, &context).map_err(|_| ShimError::invalid("no keying material of that length"))?;
        Ok(out)
    }

    pub fn paths(&self) -> Vec<PathInfo> {
        self.inner
            .paths()
            .iter()
            .map(|path| PathInfo {
                relay: match path.remote_addr() {
                    TransportAddr::Relay(url) => Some(url.to_string()),
                    _ => None,
                },
                address: format!("{:?}", path.remote_addr()),
                selected: path.is_selected(),
                rtt_micros: path.rtt().as_micros() as u64,
            })
            .collect()
    }

    pub async fn paths_changed(&self) -> bool {
        self.path_events.lock().await.next().await.is_some()
    }

    pub fn close(&self, code: u32, reason: Vec<u8>) {
        self.inner.close(VarInt::from_u32(code), &reason);
    }

    pub async fn closed(&self) -> Option<u32> {
        application_code(self.inner.closed().await)
    }

    pub fn close_code(&self) -> Option<u32> {
        self.inner.close_reason().and_then(application_code)
    }
}

fn application_code(error: ConnectionError) -> Option<u32> {
    match error {
        ConnectionError::ApplicationClosed(close) => u32::try_from(close.error_code.into_inner()).ok(),
        _ => None,
    }
}

#[derive(uniffi::Object)]
pub struct MessageStream {
    send: Mutex<SendStream>,
    recv: Mutex<RecvStream>,
}

impl MessageStream {
    fn new(send: SendStream, recv: RecvStream) -> Self {
        Self { send: Mutex::new(send), recv: Mutex::new(recv) }
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl MessageStream {
    pub async fn send(&self, message: Bytes, limit: u32) -> Result<(), ShimError> {
        let Bytes(message) = message;
        let length = u32::try_from(message.len()).ok().filter(|length| *length <= limit).ok_or(ShimError::TooLarge { limit: limit.into() })?;
        let mut send = self.send.lock().await;
        send.write_all(&length.to_be_bytes()).await.map_err(ShimError::closed)?;
        send.write_all(&message).await.map_err(ShimError::closed)
    }

    pub async fn receive(&self, limit: u32) -> Result<Option<Bytes>, ShimError> {
        let mut recv = self.recv.lock().await;
        let mut prefix = [0u8; 4];
        match recv.read_exact(&mut prefix).await {
            Ok(()) => {}
            Err(ReadExactError::FinishedEarly(0)) => return Ok(None),
            Err(error) => return Err(ShimError::closed(error)),
        }
        let length = u32::from_be_bytes(prefix);
        if length > limit {
            return Err(ShimError::TooLarge { limit: limit.into() });
        }
        let mut message = vec![0; length as usize];
        recv.read_exact(&mut message).await.map_err(ShimError::closed)?;
        Ok(Some(Bytes(message)))
    }

    pub async fn finish(&self) {
        let _ = self.send.lock().await.finish();
        let _ = self.recv.lock().await.stop(VarInt::from_u32(0));
    }
}
