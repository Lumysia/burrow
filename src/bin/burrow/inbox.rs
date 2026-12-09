use std::{collections::VecDeque, sync::Arc};

use burrow::{
    Attachment,
    app::{BurrowEvent, BurrowEvents, InboxEntry, InboxEntryKind},
    ffi::BurrowRoomEvent,
};
use serde_json::{Value, json};
use tokio::sync::broadcast;

const KEPT: usize = 1000;

pub struct Inbox {
    events: std::sync::Mutex<VecDeque<Value>>,
    live: broadcast::Sender<Value>,
}

pub fn hex(bytes: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(bytes)
}

pub fn attachment_id(attachment: &Attachment) -> String {
    data_encoding::BASE32_NOPAD.encode(&postcard::to_stdvec(attachment).expect("an attachment encodes")).to_lowercase()
}

pub fn entry(person: &str, entry: &InboxEntry) -> Value {
    json!({
        "event": match entry.kind { InboxEntryKind::Direct => "direct", InboxEntryKind::Letter => "letter", InboxEntryKind::Group => "group" },
        "with": person,
        "author": entry.author,
        "seq": entry.seq,
        "id": hex(&entry.id),
        "mine": entry.mine,
        "delivered": entry.delivered,
        "sent": entry.sent,
        "text": entry.text,
        "edited": entry.edited,
        "deleted": entry.retracted,
        "reply_to": entry.reply_to.as_deref().map(hex),
        "attachments": entry.attachments.iter().map(|a| json!({
            "id": attachment_id(a),
            "name": a.name,
            "mime": a.mime,
            "size": a.size,
        })).collect::<Vec<_>>(),
    })
}

pub fn room_event(event: &BurrowRoomEvent) -> Value {
    match event {
        BurrowRoomEvent::Joined { slot, name } => json!({ "event": "joined", "slot": slot, "name": name }),
        BurrowRoomEvent::Back { slot, name } => json!({ "event": "back", "slot": slot, "name": name }),
        BurrowRoomEvent::Away { slot, name } => json!({ "event": "away", "slot": slot, "name": name }),
        BurrowRoomEvent::Left { slot, name } => json!({ "event": "left", "slot": slot, "name": name }),
        BurrowRoomEvent::Path { slot, relayed } => json!({ "event": "path", "slot": slot, "relayed": relayed }),
        BurrowRoomEvent::Reconnecting { reason } => json!({ "event": "reconnecting", "reason": reason }),
        BurrowRoomEvent::Reconnected { seconds } => json!({ "event": "reconnected", "after_ms": (seconds * 1000.0) as u64 }),
        BurrowRoomEvent::Ended { reason } => json!({ "event": "ended", "reason": reason }),
        BurrowRoomEvent::Said { slot, name, text, sent } => {
            json!({ "event": "said", "slot": slot, "name": name, "text": text, "sent": sent })
        }
    }
}

fn describe(event: &BurrowEvent) -> Value {
    match event {
        BurrowEvent::Message { person, entry: e, muted } => {
            let mut value = entry(person, e);
            value["muted"] = (*muted).into();
            value
        }
        BurrowEvent::Synced => json!({ "event": "synced" }),
        BurrowEvent::Request { person, name } => json!({ "event": "request", "from": person, "name": name }),
        BurrowEvent::Accepted { person, name } => json!({ "event": "accepted", "from": person, "name": name }),
        BurrowEvent::Declined { person } => json!({ "event": "declined", "from": person }),
        BurrowEvent::Removed { person } => json!({ "event": "removed", "from": person }),
        BurrowEvent::Moved { from, to } => json!({ "event": "moved", "from": from, "to": to }),
        BurrowEvent::Held { person, ids } => {
            json!({ "event": "held", "to": person, "ids": ids.iter().map(|id| hex(id)).collect::<Vec<_>>() })
        }
        BurrowEvent::Delivered { person, ids } => {
            json!({ "event": "delivered", "to": person, "ids": ids.iter().map(|id| hex(id)).collect::<Vec<_>>() })
        }
        BurrowEvent::Profile { person, profile } => json!({ "event": "profile", "from": person, "name": profile.name }),
        BurrowEvent::Presence { person, device, presence } => {
            json!({ "event": "presence", "from": person, "device": device, "presence": format!("{presence:?}").to_lowercase() })
        }
        BurrowEvent::Devices => json!({ "event": "devices" }),
        BurrowEvent::ThisDeviceRemoved => json!({ "event": "this_device_removed" }),
        BurrowEvent::Room { event } => room_event(event),
        BurrowEvent::RoomOpenedAgain => json!({ "event": "room_opened_again" }),
        BurrowEvent::GroupJoined { group } => json!({ "event": "group_joined", "group": group }),
        BurrowEvent::GroupChanged { group } => json!({ "event": "group_changed", "group": group }),
        BurrowEvent::GroupLeft { group } => json!({ "event": "group_left", "group": group }),
        BurrowEvent::GroupSeatEmptied { group, person } => json!({ "event": "group_seat_emptied", "group": group, "person": person }),
        BurrowEvent::Moment { moment } => {
            let mut value = crate::groups::moment(moment);
            value["event"] = json!("moment");
            value
        }
        BurrowEvent::MomentDeleted { moment } => json!({ "event": "moment_deleted", "moment": hex(moment) }),
        BurrowEvent::NotKept { person, id, attachment, reason } => {
            json!({ "event": "not_kept", "with": person, "id": hex(id), "attachment": attachment, "reason": reason })
        }
        BurrowEvent::Trouble { reason } => json!({ "event": "trouble", "reason": reason }),
        BurrowEvent::Read { person, reader, up_to } => json!({ "event": "read", "with": person, "reader": reader, "up_to": up_to }),
        BurrowEvent::MailChanged { status } => json!({
            "event": "mail",
            "state": format!("{:?}", status.state).to_lowercase(),
            "address": status.address,
            "note": status.note,
        }),
        BurrowEvent::Retracted { person, id } => json!({ "event": "deleted", "with": person, "id": hex(id) }),
        BurrowEvent::Edited { person, entry: edited } => {
            let mut shown = entry(person, edited);
            shown["event"] = json!("edited");
            shown
        }
        BurrowEvent::History { person, added } => json!({ "event": "history", "person": person, "added": added }),
        BurrowEvent::Syncing { device, conversations, messages } => {
            json!({ "event": "syncing", "device": device, "conversations": conversations, "messages": messages })
        }
    }
}

pub struct Sink {
    pub inbox: Arc<Inbox>,
    pub room: Arc<Inbox>,
    pub reopened: tokio::sync::mpsc::UnboundedSender<()>,
}

impl BurrowEvents for Sink {
    fn event(&self, event: BurrowEvent) {
        if let BurrowEvent::Trouble { reason } = &event {
            eprintln!("{reason}");
        }
        if matches!(event, BurrowEvent::RoomOpenedAgain) {
            let _ = self.reopened.send(());
        }
        let target = if matches!(event, BurrowEvent::Room { .. } | BurrowEvent::RoomOpenedAgain) { &self.room } else { &self.inbox };
        target.push(describe(&event));
    }
}

impl Inbox {
    pub fn new() -> Self {
        Self { events: std::sync::Mutex::new(VecDeque::new()), live: broadcast::channel(256).0 }
    }

    pub fn push(&self, event: Value) {
        let mut events = self.events.lock().expect("events");
        if events.len() >= KEPT {
            events.pop_front();
        }
        events.push_back(event.clone());
        let _ = self.live.send(event);
    }

    pub fn all(&self) -> Vec<Value> {
        self.events.lock().expect("events").iter().cloned().collect()
    }

    pub fn follow(&self) -> broadcast::Receiver<Value> {
        self.live.subscribe()
    }
}
