use std::sync::{Arc, Weak};

use tokio::sync::mpsc;

use super::{
    App, Profile,
    inbox::{InboxEntry, InboxEntryKind, Incoming, letter_id},
};
use crate::{Message, Node, Presence, ffi::BurrowRoomEvent};

const BATCH: usize = 256;

#[derive(Clone, Debug, uniffi::Enum)]
pub enum BurrowEvent {
    Synced,
    Message { person: String, entry: InboxEntry, muted: bool },
    Request { person: String, name: String },
    Accepted { person: String, name: String },
    Declined { person: String },
    Removed { person: String },
    Moved { from: String, to: String },
    Delivered { person: String, ids: Vec<Vec<u8>> },
    Held { person: String, ids: Vec<Vec<u8>> },
    Profile { person: String, profile: Profile },
    Presence { person: String, device: String, presence: Presence },
    Devices,
    ThisDeviceRemoved,
    Room { event: BurrowRoomEvent },
    RoomOpenedAgain,
    GroupJoined { group: String },
    GroupChanged { group: String },
    GroupLeft { group: String },
    GroupSeatEmptied { group: String, person: String },
    Moment { moment: super::MomentInfo },
    MomentDeleted { moment: Vec<u8> },
    NotKept { person: String, id: Vec<u8>, attachment: String, reason: String },
    Trouble { reason: String },
    History { person: String, added: u64 },
    Syncing { device: String, conversations: u64, messages: u64 },
    Retracted { person: String, id: Vec<u8> },
    Edited { person: String, entry: InboxEntry },
    Read { person: String, reader: String, up_to: u64 },
    MailChanged { status: crate::MailStatus },
}

#[uniffi::export(with_foreign)]
pub trait BurrowEvents: Send + Sync {
    fn event(&self, event: BurrowEvent);
}

#[derive(Clone)]
pub(crate) struct Emitter(mpsc::UnboundedSender<BurrowEvent>);

impl Emitter {
    pub fn new(sink: Arc<dyn BurrowEvents>) -> Self {
        let (sender, mut events) = mpsc::unbounded_channel::<BurrowEvent>();
        tokio::spawn(async move {
            while let Some(event) = events.recv().await {
                sink.event(event);
            }
        });
        Self(sender)
    }

    pub fn event(&self, event: BurrowEvent) {
        let _ = self.0.send(event);
    }
}

struct Reading(tokio::task::JoinHandle<()>);

impl Drop for Reading {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(crate) async fn pump(me: Weak<App>, node: Arc<Node>) {
    let (sender, mut received) = mpsc::unbounded_channel();
    let _reading = Reading(tokio::spawn(async move {
        while let Some(message) = node.next_message().await {
            if sender.send(message).is_err() {
                return;
            }
        }
    }));
    while let Some(first) = received.recv().await {
        let mut batch = vec![first];
        while batch.len() < BATCH
            && let Ok(more) = received.try_recv()
        {
            batch.push(more);
        }
        let Some(burrow) = me.upgrade() else { return };
        burrow.handle(batch).await;
    }
}

pub(crate) fn entry(id: Vec<u8>, kind: InboxEntryKind, author: String, mine: bool, sent: u64, text: String) -> InboxEntry {
    InboxEntry {
        seq: 0,
        id,
        kind,
        author,
        mine,
        sent,
        received: 0,
        text,
        reply_to: None,
        attachments: Vec::new(),
        delivered: !mine,
        edited: None,
        retracted: false,
        held: false,
    }
}

impl App {
    pub(crate) fn emit(&self, event: BurrowEvent) {
        self.ground.events.event(event);
    }

    async fn handle(self: &Arc<Self>, batch: Vec<(crate::session::Peer, Message)>) {
        let mut incoming = Vec::new();
        let mut confirm = Vec::new();
        let mut heard = std::collections::BTreeSet::new();
        let mut reach = false;
        for (peer, message) in batch {
            reach |= matches!(message, Message::Reached | Message::Synced | Message::History { .. } | Message::Direct { mine: true, .. });
            let from = peer.person().map(|p| p.to_text()).unwrap_or_default();
            heard.insert(from.clone());
            let event = match message {
                Message::Direct { id, with, mine, sent, text, reply_to, attachments } => {
                    confirm.push(id.clone());
                    let author = if mine { self.node.person().map(|p| p.to_text()).unwrap_or_default() } else { with.clone() };
                    let mut entry = entry(id, InboxEntryKind::Direct, author, mine, sent, text);
                    entry.reply_to = reply_to;
                    entry.attachments = attachments;
                    incoming.push(Incoming { person: with, entry });
                    None
                }
                Message::Changed { id, with, mine, sent, on, text } => {
                    confirm.push(id);
                    let author = if mine { self.me_text() } else { with.clone() };
                    self.take_change(&with, super::inbox::Change { on, author, text, at: sent }).await;
                    None
                }
                Message::Read { id, with, up_to } => {
                    confirm.push(id);
                    self.take_read(&with, with.clone(), up_to).await;
                    None
                }
                Message::History { bytes } => {
                    self.take_history(peer.device.endpoint, bytes).await;
                    None
                }
                Message::Moment { id, notes, .. } => {
                    super::moments::take_message(self, id, notes).await;
                    None
                }
                Message::Letter { id, sent, body } => {
                    confirm.push(id);
                    incoming.push(Incoming { person: from.clone(), entry: letter_entry(&from, sent, &body) });
                    None
                }
                Message::Request { name } => Some(BurrowEvent::Request { person: from, name }),
                Message::Accept { name } => {
                    if let Some(friend) = peer.person() {
                        self.share_prekey(friend).await;
                    }
                    Some(BurrowEvent::Accepted { person: from, name })
                }
                Message::Decline => Some(BurrowEvent::Declined { person: from }),
                Message::Remove => {
                    self.forget_profile(&from);
                    Some(BurrowEvent::Removed { person: from })
                }
                Message::Moved { from, to } => Some(BurrowEvent::Moved { from, to }),
                Message::Delivered { ids } => match self.inbox.delivered(&from, &ids).await {
                    Ok(marked) if !marked.is_empty() => Some(BurrowEvent::Delivered { person: from, ids: marked }),
                    Ok(_) => None,
                    Err(error) => {
                        self.trouble(error);
                        None
                    }
                },
                Message::Presence(presence) => {
                    self.heard_presence(&from, &peer.device.endpoint.to_z32(), &presence);
                    Some(BurrowEvent::Presence { person: from, device: peer.device.endpoint.to_z32(), presence })
                }
                Message::Profile { name, picture, fields } => self.heard_profile(&from, Profile { name, picture, fields }).await,
                Message::ProfileOf { person, name, picture, fields } => {
                    self.heard_profile(&person, Profile { name, picture, fields }).await
                }
                Message::Synced => {
                    for event in self.take_synced().await {
                        self.emit(event);
                    }
                    None
                }
                Message::Reached => None,
                Message::PictureAsk { hash } => {
                    self.answer_picture(&from, hash);
                    None
                }
                Message::Picture { hash, bytes } => self.heard_picture(&from, hash, bytes).await,
            };
            if let Some(event) = event {
                self.emit(event);
            }
        }
        for person in heard {
            self.tell_profile_if_due(&person);
        }
        if incoming.is_empty() {
            if reach {
                self.apply_reach().await;
            }
            return;
        }
        let (stored, dropped) = match self.inbox.add(incoming, crate::now()).await {
            Ok(added) => added,
            Err(error) => return self.trouble(error),
        };
        while let Err(error) = self.ground.store.flush().await {
            self.trouble(error);
            tokio::time::sleep(std::time::Duration::from_secs(5)).await;
        }
        if !confirm.is_empty() {
            self.node.confirm(&confirm).await;
        }
        self.forget_attachments(dropped).await;
        for Incoming { person, entry } in stored {
            self.prefetch(&person, &entry);
            let muted = self.is_muted(&person);
            self.emit(BurrowEvent::Message { person, entry, muted });
        }
        if reach {
            self.apply_reach().await;
        }
    }

    pub(crate) async fn apply_reach(&self) {
        let mut marks: std::collections::BTreeMap<(String, bool), Vec<Vec<u8>>> = std::collections::BTreeMap::new();
        for (person, id, delivered) in self.node.sent_reach() {
            marks.entry((person.to_text(), delivered)).or_default().push(id);
        }
        for ((person, delivered), ids) in marks {
            let marked = if delivered { self.inbox.delivered(&person, &ids).await } else { self.inbox.held(&person, &ids).await };
            match marked {
                Ok(ids) if ids.is_empty() => {}
                Ok(ids) if delivered => self.emit(BurrowEvent::Delivered { person, ids }),
                Ok(ids) => self.emit(BurrowEvent::Held { person, ids }),
                Err(error) => self.trouble(error),
            }
        }
    }

    pub(crate) fn prefetch(self: &Arc<Self>, person: &str, entry: &InboxEntry) {
        let limit = self.ground.config.prefetch;
        let from = crate::PersonId::from_text(&entry.author);
        let Some(from) = from else { return };
        for attachment in entry.attachments.iter().filter(|a| a.size <= limit).cloned() {
            let (me, person, id) = (Arc::downgrade(self), person.to_string(), entry.id.clone());
            tokio::spawn(async move {
                let Some(burrow) = me.upgrade() else { return };
                if let Err(error) = burrow.node.prefetch_attachment(from, &attachment).await {
                    burrow.emit(BurrowEvent::NotKept { person, id, attachment: attachment.name, reason: error.to_string() });
                }
            });
        }
    }

    pub(crate) async fn collect_letters(&self) {
        let letters = self.node.collect().await;
        if letters.is_empty() {
            return;
        }
        let kept: Vec<Vec<u8>> = letters.iter().map(|(_, id, _)| id.to_vec()).collect();
        let incoming = letters
            .into_iter()
            .map(|(from, _, letter)| {
                let from = from.to_text();
                Incoming { entry: letter_entry(&from, letter.sent, &letter.body), person: from }
            })
            .collect();
        match self.inbox.add(incoming, crate::now()).await {
            Ok((stored, dropped)) => {
                match self.ground.store.flush().await {
                    Ok(()) => self.node.confirm(&kept).await,
                    Err(error) => self.trouble(error),
                }
                self.forget_attachments(dropped).await;
                for Incoming { person, entry } in stored {
                    let muted = self.is_muted(&person);
                    self.emit(BurrowEvent::Message { person, entry, muted });
                }
            }
            Err(error) => self.trouble(error),
        }
    }

    pub(crate) async fn keep_own(&self, person: &str, entry: InboxEntry) -> Result<InboxEntry, crate::Error> {
        let (stored, dropped) = self.inbox.add(vec![Incoming { person: person.to_string(), entry }], crate::now()).await?;
        self.flush().await?;
        self.forget_attachments(dropped).await;
        stored.into_iter().next().map(|i| i.entry).ok_or_else(|| crate::Error::Storage("the message was kept already".into()))
    }
}

pub(crate) fn own_entry(id: Vec<u8>, kind: InboxEntryKind, me: String, sent: u64, text: String) -> InboxEntry {
    entry(id, kind, me, true, sent, text)
}

fn letter_entry(from: &str, sent: u64, body: &[u8]) -> InboxEntry {
    match crate::letter_item(body) {
        Some((id, text)) => {
            entry(id.to_vec(), InboxEntryKind::Direct, from.into(), false, sent, String::from_utf8_lossy(text).into_owned())
        }
        None => {
            entry(letter_id(from, sent, body), InboxEntryKind::Letter, from.into(), false, sent, String::from_utf8_lossy(body).into_owned())
        }
    }
}
