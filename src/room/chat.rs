use std::collections::VecDeque;

use super::*;

pub(super) const UNI_CHAT: u8 = 2;
pub const MAX_SAY: usize = 512;
const BACKLOG: usize = 20;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Line {
    seq: u64,
    slot: u16,
    name: String,
    text: String,
    sent: u64,
}

#[derive(Default)]
pub(super) struct Chat {
    next: u64,
    backlog: VecDeque<Line>,
    writers: HashMap<u16, mpsc::UnboundedSender<Line>>,
    seen: u64,
}

fn fits(text: &str) -> Result<(), Error> {
    if text.len() > MAX_SAY {
        return Err(Error::Refused(format!("a room line is at most {MAX_SAY} bytes")));
    }
    Ok(())
}

impl Shared {
    pub(super) fn hear(&self, slot: u16, text: String) {
        if fits(&text).is_err() {
            return;
        }
        let name = if slot == HOST {
            self.me.name.clone()
        } else {
            match self.guests.lock().expect("guests").get(&slot) {
                Some(guest) => guest.name.clone(),
                None => return,
            }
        };
        let line = {
            let mut chat = self.chat.lock().expect("chat");
            chat.next += 1;
            let line = Line { seq: chat.next, slot, name, text, sent: crate::now() };
            chat.backlog.push_back(line.clone());
            if chat.backlog.len() > BACKLOG {
                chat.backlog.pop_front();
            }
            chat.writers.retain(|_, writer| writer.send(line.clone()).is_ok());
            line
        };
        self.said(line);
    }

    fn said(&self, line: Line) {
        if !self.ignores(line.slot) {
            self.tell(RoomEvent::Said { slot: line.slot, name: line.name, text: line.text, sent: line.sent });
        }
    }

    pub(super) fn open_chat(&self, slot: u16, session: Arc<Session>, rostered: Option<oneshot::Receiver<()>>) {
        let (writer, mut lines) = mpsc::unbounded_channel();
        {
            let mut chat = self.chat.lock().expect("chat");
            for line in &chat.backlog {
                let _ = writer.send(line.clone());
            }
            chat.writers.insert(slot, writer);
        }
        tokio::spawn(async move {
            if let Some(rostered) = rostered {
                let _ = rostered.await;
            }
            let Ok(mut stream) = session.open_uni().await else { return };
            if stream.send(&[UNI_CHAT]).await.is_err() {
                return;
            }
            while let Some(line) = lines.recv().await {
                if stream.send(&postcard::to_stdvec(&line).expect("encodes")).await.is_err() {
                    return;
                }
            }
        });
    }

    pub(super) async fn read_chat(&self, mut stream: Receiver) {
        while let Ok(Some(frame)) = stream.recv().await {
            let Some(line) = crate::strict::<Line>(&frame) else { continue };
            if line.text.len() > MAX_SAY {
                continue;
            }
            {
                let mut chat = self.chat.lock().expect("chat");
                if line.seq <= chat.seen {
                    continue;
                }
                chat.seen = line.seq;
            }
            self.said(line);
        }
    }
}

impl Room {
    pub async fn say(&self, text: String) -> Result<(), Error> {
        fits(&text)?;
        if self.shared.hosting {
            self.shared.hear(HOST, text);
            return Ok(());
        }
        let host = self.shared.host.lock().expect("host").clone();
        let host = host.filter(|s| s.connection().close_reason().is_none());
        let host = host.ok_or_else(|| Error::Refused("the host is away; nothing was said".into()))?;
        let mut stream = host.open_uni().await?;
        stream.send(&[[UNI_CONTROL].as_slice(), &encode(&Control::Say { text })].concat()).await?;
        stream.finish().await
    }
}
