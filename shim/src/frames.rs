use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, Mutex},
    time::Duration,
};

use tokio::{
    io::{AsyncRead, AsyncReadExt},
    sync::{Notify, Semaphore, watch},
    task::JoinSet,
};
use tokio_util::sync::CancellationToken;

use crate::byte_string::Bytes;
use crate::connection::SMALL_BYTES;

pub(crate) const FRAMES_AT_ONCE: u32 = 32;
pub(crate) const FRAME_BYTES: usize = 1 << 20;
pub(crate) const TAG_BYTES: usize = 4;
pub(crate) const FRAME_TIME: Duration = Duration::from_secs(30);
const READER_TIME: Duration = Duration::from_secs(2);
const WAITING: usize = 8;

#[derive(uniffi::Object, Default)]
pub struct FrameInbox {
    waiting: Mutex<VecDeque<Vec<u8>>>,
    arrived: Notify,
    ended: CancellationToken,
}

impl FrameInbox {
    fn put(&self, frame: Vec<u8>) {
        let mut waiting = self.waiting.lock().unwrap();
        if waiting.len() == WAITING {
            waiting.pop_front();
        }
        waiting.push_back(frame);
        self.arrived.notify_one();
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl FrameInbox {
    pub async fn next(&self) -> Option<Bytes> {
        loop {
            if self.ended.is_cancelled() {
                return None;
            }
            if let Some(frame) = self.waiting.lock().unwrap().pop_front() {
                return Some(Bytes(frame));
            }
            self.ended.run_until_cancelled(self.arrived.notified()).await?;
        }
    }

    pub fn end(&self) {
        self.ended.cancel();
        self.waiting.lock().unwrap().clear();
    }
}

#[derive(Clone, Default)]
pub(crate) struct FrameReaders(Arc<watch::Sender<HashMap<u32, Arc<FrameInbox>>>>);

impl FrameReaders {
    pub(crate) fn read(&self, tag: u32) -> Arc<FrameInbox> {
        let inbox = Arc::new(FrameInbox::default());
        self.0.send_modify(|readers| {
            if let Some(earlier) = readers.insert(tag, inbox.clone()) {
                earlier.end();
            }
        });
        inbox
    }

    async fn reader(&self, tag: u32) -> Option<Arc<FrameInbox>> {
        let mut readers = self.0.subscribe();
        let reader = tokio::time::timeout(READER_TIME, readers.wait_for(|readers| readers.contains_key(&tag))).await.ok()?.ok()?;
        reader.get(&tag).filter(|inbox| !inbox.ended.is_cancelled()).cloned()
    }

    async fn take(&self, mut stream: impl AsyncRead + Unpin, arriving: &Semaphore) -> Option<()> {
        let inbox = self.reader(stream.read_u32().await.ok()?).await?;
        let whole = async {
            let mut frame = Vec::new();
            (&mut stream).take(SMALL_BYTES as u64).read_to_end(&mut frame).await.ok()?;
            if frame.len() < SMALL_BYTES {
                return Some(frame);
            }
            let _room = arriving.acquire_many(FRAME_BYTES as u32).await.ok()?;
            let left = FRAME_BYTES - TAG_BYTES - frame.len();
            stream.take(left as u64 + 1).read_to_end(&mut frame).await.ok()?;
            Some(frame).filter(|frame| frame.len() <= FRAME_BYTES - TAG_BYTES)
        };
        inbox.put(inbox.ended.run_until_cancelled(whole).await??);
        Some(())
    }

    pub(crate) async fn follow(self, connection: iroh::endpoint::Connection, arriving: Arc<Semaphore>) {
        let mut taking = JoinSet::new();
        loop {
            tokio::select! {
                Some(_) = taking.join_next() => {}
                arrived = connection.accept_uni() => {
                    let Ok(stream) = arrived else { return };
                    let (readers, arriving) = (self.clone(), arriving.clone());
                    taking.spawn(async move { tokio::time::timeout(FRAME_TIME, readers.take(stream, &arriving)).await });
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use tokio::{io::AsyncWriteExt, time::Instant};

    use super::*;

    fn stream(tag: u32, size: usize) -> std::io::Cursor<Vec<u8>> {
        let mut bytes = tag.to_be_bytes().to_vec();
        bytes.resize(TAG_BYTES + size, 7);
        std::io::Cursor::new(bytes)
    }

    #[tokio::test(start_paused = true)]
    async fn a_frame_ahead_of_its_channel_waits_for_the_reader() {
        let (readers, room) = (FrameReaders::default(), Semaphore::new(FRAME_BYTES));
        let read = async {
            tokio::time::sleep(READER_TIME / 2).await;
            readers.read(3).next().await
        };
        let (taken, frame) = tokio::join!(readers.take(stream(3, 5), &room), read);
        assert!(taken.is_some());
        assert_eq!(frame.unwrap().0, vec![7; 5]);
    }

    #[tokio::test(start_paused = true)]
    async fn a_frame_nobody_reads_is_refused_unread() {
        let (readers, room) = (FrameReaders::default(), Semaphore::new(FRAME_BYTES));
        let (mut far, near) = tokio::io::duplex(TAG_BYTES);
        far.write_all(&3u32.to_be_bytes()).await.unwrap();
        let began = Instant::now();
        assert!(readers.take(near, &room).await.is_none());
        assert_eq!(began.elapsed(), READER_TIME);
        assert!(far.write_all(&[1]).await.is_err());
        readers.read(4).end();
        let began = Instant::now();
        assert!(readers.take(stream(4, 5), &room).await.is_none());
        assert_eq!(began.elapsed(), Duration::ZERO);
    }

    #[tokio::test(start_paused = true)]
    async fn big_frames_count_against_what_may_arrive_at_once() {
        let (readers, room) = (FrameReaders::default(), Semaphore::new(FRAME_BYTES));
        let inbox = readers.read(3);
        let (mut far, near) = tokio::io::duplex(FRAME_BYTES);
        far.write_all(&stream(3, SMALL_BYTES).into_inner()).await.unwrap();
        let mut held = Box::pin(readers.take(near, &room));
        assert!(tokio::time::timeout(FRAME_TIME, &mut held).await.is_err());
        assert_eq!(room.available_permits(), 0);
        assert!(readers.take(stream(3, 5), &room).await.is_some());
        assert!(tokio::time::timeout(FRAME_TIME, readers.take(stream(3, SMALL_BYTES), &room)).await.is_err());
        drop(held);
        assert_eq!(room.available_permits(), FRAME_BYTES);
        assert!(readers.take(stream(3, FRAME_BYTES - TAG_BYTES), &room).await.is_some());
        assert!(readers.take(stream(3, FRAME_BYTES), &room).await.is_none());
        assert_eq!(inbox.next().await.unwrap().0.len(), 5);
        assert_eq!(inbox.next().await.unwrap().0.len(), FRAME_BYTES - TAG_BYTES);
    }

    #[tokio::test]
    async fn a_slow_reader_keeps_only_the_newest_frames() {
        let (readers, room) = (FrameReaders::default(), Semaphore::new(FRAME_BYTES));
        let inbox = readers.read(3);
        for size in 0..WAITING + 2 {
            readers.take(stream(3, size), &room).await.unwrap();
        }
        assert_eq!(inbox.next().await.unwrap().0.len(), 2);
        assert_eq!(inbox.waiting.lock().unwrap().len(), WAITING - 1);
        inbox.end();
        assert!(inbox.next().await.is_none());
    }
}
