use std::sync::Arc;

use super::{
    App, BurrowEvent,
    groups::{group_id, read_data_id},
    inbox::{Applied, Change, Forgotten, InboxEntry},
};
use crate::{Error, groups::Payload};

const GROUP: &str = "group-";

fn message_id(id: &[u8]) -> Result<[u8; 16], Error> {
    id.try_into().map_err(|_| Error::Refused("not a message id".into()))
}

impl App {
    async fn own_message(&self, conversation: &str, id: &[u8]) -> Result<InboxEntry, Error> {
        let entry = self.inbox.entry(conversation, id).await?.ok_or_else(|| Error::Refused("no such message here".into()))?;
        if !entry.mine || entry.author != self.me_text() {
            return Err(Error::Refused("only the author changes a message".into()));
        }
        if entry.retracted {
            return Err(Error::Refused("the message was deleted".into()));
        }
        Ok(entry)
    }

    async fn send_change(&self, conversation: &str, id: &[u8], text: Option<String>) -> Result<(), Error> {
        match conversation.strip_prefix(GROUP) {
            Some(group) => {
                let on = read_data_id(id)?;
                let payload = match text {
                    Some(text) => Payload::Edit { on, text },
                    None => Payload::Retract { on },
                };
                self.act(group, |group, device, keys, _, _| {
                    group.send(device, keys, &payload, crate::now()).map(|(_, entries)| entries).map_err(super::groups::refused)
                })
                .await
                .map(|_| ())
            }
            None => {
                self.node.send_change(super::circle::person(conversation)?, message_id(id)?, text).await?;
                Ok(())
            }
        }
    }

    pub async fn delete_for_everyone(&self, conversation: &str, id: &[u8]) -> Result<(), Error> {
        self.own_message(conversation, id).await?;
        self.send_change(conversation, id, None).await?;
        let change = Change { on: id.to_vec(), author: self.me_text(), text: None, at: crate::now() };
        self.apply_change(conversation, change, false).await
    }

    pub async fn edit_message(&self, conversation: &str, id: &[u8], text: String) -> Result<InboxEntry, Error> {
        let entry = self.own_message(conversation, id).await?;
        if text.len() > crate::MAX_TEXT {
            return Err(Error::Refused("the message is too long".into()));
        }
        if text.trim().is_empty() && entry.attachments.is_empty() {
            return Err(Error::Refused("an edit needs text; delete the message instead".into()));
        }
        self.send_change(conversation, id, Some(text.clone())).await?;
        let change = Change { on: id.to_vec(), author: self.me_text(), text: Some(text), at: crate::now() };
        self.apply_change(conversation, change, false).await?;
        self.inbox.entry(conversation, id).await?.ok_or_else(|| Error::Refused("no such message here".into()))
    }

    pub(crate) async fn apply_change(&self, conversation: &str, change: Change, tell: bool) -> Result<(), Error> {
        match self.inbox.apply(conversation, change, crate::now()).await? {
            Applied::Changed(entry, dropped) => {
                self.ground.store.flush().await?;
                self.forget_attachments(dropped).await;
                if tell {
                    self.emit(match entry.retracted {
                        true => BurrowEvent::Retracted { person: conversation.to_string(), id: entry.id },
                        false => BurrowEvent::Edited { person: conversation.to_string(), entry },
                    });
                }
                Ok(())
            }
            Applied::Waiting | Applied::Nothing => Ok(()),
        }
    }

    pub(crate) async fn take_change(&self, conversation: &str, change: Change) {
        if let Err(error) = self.apply_change(conversation, change, true).await {
            self.trouble(error);
        }
    }

    pub async fn delete_for_me(self: &Arc<Self>, conversation: &str, ids: Vec<Vec<u8>>) -> Result<(), Error> {
        self.forget_here(conversation, Forgotten { cleared: 0, ids: ids.into() }).await
    }

    pub async fn clear_conversation(self: &Arc<Self>, conversation: &str) -> Result<(), Error> {
        let cleared = self.inbox.last_sent(conversation).await?.saturating_add(1);
        self.forget_here(conversation, Forgotten { cleared, ids: Default::default() }).await
    }

    async fn forget_here(self: &Arc<Self>, conversation: &str, forgotten: Forgotten) -> Result<(), Error> {
        if let Some(group) = conversation.strip_prefix(GROUP) {
            group_id(group)?;
        } else {
            super::circle::person(conversation)?;
        }
        let (_, dropped) = self.inbox.forget_ids(conversation, forgotten.clone(), crate::now()).await?;
        self.ground.store.flush().await?;
        self.forget_attachments(dropped).await;
        let me = self.node.id();
        let devices: Vec<iroh::EndpointId> = self
            .node
            .own_list()
            .map(|list| list.devices().iter().map(|e| e.device.endpoint).filter(|d| *d != me && self.node.connected(d)).collect())
            .unwrap_or_default();
        let app = self.clone();
        let conversation = conversation.to_string();
        tokio::spawn(async move {
            for device in devices {
                let _ = app.tell_forgotten(device, conversation.clone(), forgotten.clone()).await;
            }
        });
        Ok(())
    }

    pub(crate) async fn take_forgotten(&self, conversation: String, forgotten: Forgotten) -> Result<(), Error> {
        let (gone, dropped) = self.inbox.forget_ids(&conversation, forgotten, crate::now()).await?;
        self.ground.store.flush().await?;
        self.forget_attachments(dropped).await;
        if gone > 0 {
            self.emit(BurrowEvent::History { person: conversation, added: 0 });
        }
        Ok(())
    }
}
