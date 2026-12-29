use std::{sync::Arc, time::Duration};

use iroh::{
    TransportAddr,
    endpoint::{ConnectionError, PathEventStream, ReadExactError, RecvStream, SendStream, VarInt},
};
use n0_future::StreamExt;
use tokio::{
    sync::{Mutex, Semaphore},
    task::JoinSet,
};
use tokio_util::sync::CancellationToken;

use crate::ShimError;
use crate::byte_string::Bytes;

#[derive(uniffi::Record, Clone, Debug)]
pub struct PathInfo {
    pub relay: Option<String>,
    pub address: String,
    pub selected: bool,
    pub rtt_micros: u64,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct LoadInfo {
    pub rtt_micros: u64,
    pub bits_per_second: Option<u64>,
    pub window_bytes: u64,
    pub sent_packets: u64,
    pub sent_bytes: u64,
    pub lost_packets: u64,
    pub datagram_room: u64,
}

pub(crate) const FRAMES_AT_ONCE: u32 = 32;
const FRAME_BYTES: usize = 1 << 20;
const ARRIVING_BYTES: usize = 32 << 20;
const SMALL_BYTES: usize = 64 << 10;
const LAST_WORDS: Duration = Duration::from_secs(1);

#[derive(uniffi::Object)]
pub struct Connection {
    inner: iroh::endpoint::Connection,
    path_events: Mutex<PathEventStream>,
    arriving: Arc<Semaphore>,
    frames: Mutex<JoinSet<Option<Vec<u8>>>>,
}

impl Connection {
    pub(crate) fn new(inner: iroh::endpoint::Connection) -> Self {
        let path_events = Mutex::new(inner.path_events());
        Self { inner, path_events, arriving: Arc::new(Semaphore::new(ARRIVING_BYTES)), frames: Default::default() }
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl Connection {
    pub fn remote_id(&self) -> Vec<u8> {
        self.inner.remote_id().as_bytes().to_vec()
    }

    pub async fn open(&self) -> Result<Arc<MessageStream>, ShimError> {
        let (send, recv) = self.inner.open_bi().await.map_err(ShimError::closed)?;
        Ok(Arc::new(MessageStream::new(send, recv, self.arriving.clone())))
    }

    pub async fn accept(&self) -> Option<Arc<MessageStream>> {
        let (send, recv) = self.inner.accept_bi().await.ok()?;
        Some(Arc::new(MessageStream::new(send, recv, self.arriving.clone())))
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

    pub async fn send_frame(&self, frame: Bytes, priority: i32, within_ms: u64) -> Result<bool, ShimError> {
        let Bytes(frame) = frame;
        if frame.len() > FRAME_BYTES {
            return Err(ShimError::TooLarge { limit: FRAME_BYTES as u64 });
        }
        let deadline = tokio::time::Instant::now() + Duration::from_millis(within_ms);
        let Ok(opened) = tokio::time::timeout_at(deadline, self.inner.open_uni()).await else { return Ok(false) };
        let mut send = opened.map_err(ShimError::closed)?;
        let _ = send.set_priority(priority);
        let sent = tokio::time::timeout_at(deadline, async {
            send.write_chunk(frame.into()).await.ok()?;
            send.finish().ok()?;
            send.stopped().await.ok()
        })
        .await;
        match sent {
            Ok(Some(refused)) => Ok(refused.is_none()),
            Ok(None) if self.inner.close_reason().is_some() => Err(ShimError::closed("the connection ended")),
            Ok(None) => Ok(false),
            Err(_) => {
                let _ = send.reset(VarInt::from_u32(0));
                Ok(false)
            }
        }
    }

    pub async fn receive_frame(&self) -> Option<Bytes> {
        let mut frames = self.frames.lock().await;
        loop {
            tokio::select! {
                Some(done) = frames.join_next() => {
                    if let Ok(Some(frame)) = done {
                        return Some(Bytes(frame));
                    }
                }
                arrived = self.inner.accept_uni() => {
                    let mut arrived = arrived.ok()?;
                    frames.spawn(async move { arrived.read_to_end(FRAME_BYTES).await.ok() });
                }
            }
        }
    }

    pub fn load(&self) -> Option<LoadInfo> {
        let paths = self.inner.paths();
        let path = paths.iter().find(|path| path.is_selected())?.stats();
        let total = self.inner.stats();
        Some(LoadInfo {
            rtt_micros: path.rtt.as_micros() as u64,
            bits_per_second: path.bandwidth_estimate,
            window_bytes: path.cwnd,
            sent_packets: total.sent_packets,
            sent_bytes: total.sent_bytes,
            lost_packets: total.lost_packets,
            datagram_room: self.inner.datagram_send_buffer_space() as u64,
        })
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
    arriving: Arc<Semaphore>,
    unread: CancellationToken,
    unsent: CancellationToken,
}

impl MessageStream {
    fn new(send: SendStream, recv: RecvStream, arriving: Arc<Semaphore>) -> Self {
        Self { send: Mutex::new(send), recv: Mutex::new(recv), arriving, unread: CancellationToken::new(), unsent: CancellationToken::new() }
    }

    async fn next(&self, limit: u32) -> Result<Option<Bytes>, ShimError> {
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
        let _room = if length as usize > SMALL_BYTES { Some(self.arriving.acquire_many(length.min(ARRIVING_BYTES as u32)).await.map_err(ShimError::closed)?) } else { None };
        let mut message = vec![0; length as usize];
        recv.read_exact(&mut message).await.map_err(ShimError::closed)?;
        Ok(Some(Bytes(message)))
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl MessageStream {
    pub async fn send(&self, message: Bytes, limit: u32) -> Result<(), ShimError> {
        let Bytes(message) = message;
        let length = u32::try_from(message.len()).ok().filter(|length| *length <= limit).ok_or(ShimError::TooLarge { limit: limit.into() })?;
        let mut send = self.send.lock().await;
        if self.unsent.is_cancelled() {
            return Err(ShimError::closed("this side closed the stream"));
        }
        let sent = self
            .unsent
            .run_until_cancelled(async {
                send.write_all(&length.to_be_bytes()).await?;
                send.write_all(&message).await
            })
            .await;
        match sent {
            Some(sent) => sent.map_err(ShimError::closed),
            None => {
                let _ = send.reset(VarInt::from_u32(0));
                Err(ShimError::closed("this side closed the stream"))
            }
        }
    }

    pub async fn receive(&self, limit: u32) -> Result<Option<Bytes>, ShimError> {
        self.unread.run_until_cancelled(self.next(limit)).await.unwrap_or(Ok(None))
    }

    pub async fn set_priority(&self, priority: i32) {
        let _ = self.send.lock().await.set_priority(priority);
    }

    pub fn stop_receiving(&self) {
        self.unread.cancel();
    }

    pub async fn finish(&self) {
        self.stop_receiving();
        let mut sending = tokio::time::timeout(LAST_WORDS, self.send.lock()).await;
        if let Ok(send) = &mut sending {
            let _ = send.finish();
        }
        self.unsent.cancel();
        let _ = self.recv.lock().await.stop(VarInt::from_u32(0));
    }
}
