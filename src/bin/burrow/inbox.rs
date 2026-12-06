use std::collections::VecDeque;

use burrow::{Message, session::Peer};
use serde_json::{Value, json};
use tokio::sync::{Mutex, broadcast};

const KEPT: usize = 1000;

pub struct Inbox {
    events: Mutex<VecDeque<Value>>,
    live: broadcast::Sender<Value>,
}

fn hex(bytes: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(bytes)
}

pub fn describe(peer: &Peer, message: &Message) -> Value {
    let from = peer.person().map(|p| p.to_text());
    let device = peer.device.endpoint.to_z32();
    match message {
        Message::Request { name } => json!({ "event": "request", "from": from, "device": device, "name": name }),
        Message::Accept { name } => json!({ "event": "accepted", "from": from, "name": name }),
        Message::Decline => json!({ "event": "declined", "from": from }),
        Message::Remove => json!({ "event": "removed", "from": from }),
        Message::Presence(presence) => {
            json!({ "event": "presence", "from": from, "device": device, "presence": format!("{presence:?}").to_lowercase() })
        }
        Message::Profile { name, .. } => json!({ "event": "profile", "from": from, "name": name }),
        Message::PictureAsk { .. } | Message::Picture { .. } => json!({ "event": "picture", "from": from }),
        Message::Moved { person } => json!({ "event": "moved", "from": from, "to": person }),
        Message::Letter { sent, body } => json!({ "event": "letter", "from": from, "sent": sent, "text": String::from_utf8_lossy(body) }),
        Message::Direct { id, with, mine, sent, text, reply_to, attachments } => json!({
            "event": "direct",
            "id": hex(id),
            "with": with,
            "mine": mine,
            "sent": sent,
            "text": text,
            "reply_to": reply_to.as_deref().map(hex),
            "attachments": attachments.iter().map(|a| json!({
                "id": data_encoding::BASE32_NOPAD.encode(&postcard::to_stdvec(a).expect("an attachment encodes")).to_lowercase(),
                "name": a.name,
                "mime": a.mime,
                "size": a.size,
            })).collect::<Vec<_>>(),
        }),
    }
}

impl Inbox {
    pub fn new() -> Self {
        Self { events: Mutex::new(VecDeque::new()), live: broadcast::channel(256).0 }
    }

    pub async fn push(&self, event: Value) {
        let mut events = self.events.lock().await;
        if events.len() >= KEPT {
            events.pop_front();
        }
        events.push_back(event.clone());
        let _ = self.live.send(event);
    }

    pub async fn all(&self) -> Vec<Value> {
        self.events.lock().await.iter().cloned().collect()
    }

    pub fn follow(&self) -> broadcast::Receiver<Value> {
        self.live.subscribe()
    }
}
