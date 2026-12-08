use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use super::{
    App, BurrowEvent,
    groups::{conversation, read_data_id},
    storage::{StorageKind, keys},
};
use crate::{Error, groups::Payload};

const GROUP: &str = "group-";
const SETTLE: Duration = Duration::from_secs(1);

#[derive(Default)]
pub(crate) struct Reading(Mutex<HashMap<String, Vec<u8>>>);

const READ_RECEIPTS: &str = "burrow.readReceipts";

impl App {
    pub async fn read_receipts(&self) -> bool {
        match self.node.setting(READ_RECEIPTS) {
            Some(value) => value != "off",
            None => !matches!(self.ground.store.get(keys::READ_RECEIPTS).await.ok().flatten().as_deref(), Some([0])),
        }
    }

    pub async fn set_read_receipts(&self, on: bool) -> Result<(), Error> {
        self.node.set_setting(READ_RECEIPTS, Some(if on { "on" } else { "off" }.into()))?;
        self.ground.store.later(keys::READ_RECEIPTS, vec![u8::from(on)], StorageKind::State);
        self.ground.store.flush().await
    }

    pub fn set_nickname(&self, who: &str, nickname: Option<String>) -> Result<(), Error> {
        self.node.set_nickname(super::circle::person(who)?, nickname)
    }

    pub fn set_favorite(&self, who: &str, favorite: bool) -> Result<(), Error> {
        self.node.set_favorite(super::circle::person(who)?, favorite);
        Ok(())
    }

    pub fn set_setting(&self, key: &str, value: Option<String>) -> Result<(), Error> {
        if key.starts_with("burrow.") {
            return Err(Error::Refused("keys starting with burrow. are Burrow's own".into()));
        }
        self.node.set_setting(key, value)
    }

    pub fn setting(&self, key: &str) -> Option<String> {
        self.node.setting(key)
    }

    pub async fn mark_read(self: &Arc<Self>, who: &str, up_to: u64) {
        let Some(id) = self.inbox.read_up_to(who, up_to).await else { return };
        let first = self.reading.0.lock().expect("reading").insert(who.to_string(), id).is_none();
        if !first {
            return;
        }
        let (app, who) = (self.clone(), who.to_string());
        tokio::spawn(async move {
            tokio::time::sleep(SETTLE).await;
            let Some(id) = app.reading.0.lock().expect("reading").remove(&who) else { return };
            if let Err(error) = app.tell_read(&who, id).await {
                app.trouble(error);
            }
        });
    }

    async fn tell_read(&self, who: &str, id: Vec<u8>) -> Result<(), Error> {
        let me = self.node.id();
        let devices: Vec<iroh::EndpointId> = self
            .node
            .own_list()
            .map(|list| list.devices().iter().map(|e| e.device.endpoint).filter(|d| *d != me && self.node.connected(d)).collect())
            .unwrap_or_default();
        for device in devices {
            let _ = self.tell_reads(device, vec![(who.to_string(), id.clone())]).await;
        }
        if !self.read_receipts().await {
            return Ok(());
        }
        match who.strip_prefix(GROUP) {
            Some(group) => {
                let up_to = read_data_id(&id)?;
                self.act(group, |group, device, keys, _, _| {
                    group
                        .send(device, keys, &Payload::Read { up_to }, crate::now())
                        .map(|(_, entries)| entries)
                        .map_err(super::groups::refused)
                })
                .await
                .map(|_| ())
            }
            None => {
                let Ok(up_to) = <[u8; 16]>::try_from(id.as_slice()) else { return Ok(()) };
                self.node.send_read(super::circle::person(who)?, up_to).await.map(|_| ())
            }
        }
    }

    pub(crate) async fn take_own_read(&self, who: &str, id: &[u8]) {
        match self.inbox.read_to_id(who, id).await {
            Ok(Some(up_to)) => self.emit(BurrowEvent::Read { person: who.to_string(), reader: self.me_text(), up_to }),
            Ok(None) => {}
            Err(error) => self.trouble(error),
        }
    }

    pub(crate) async fn take_read(&self, who: &str, reader: String, id: Vec<u8>) {
        if reader == self.me_text() {
            return self.take_own_read(who, &id).await;
        }
        if !self.read_receipts().await {
            return;
        }
        match self.inbox.mark_read_by(who, &reader, id).await {
            Ok(Some(up_to)) => self.emit(BurrowEvent::Read { person: who.to_string(), reader, up_to }),
            Ok(None) => {}
            Err(error) => self.trouble(error),
        }
    }

    pub(crate) async fn take_group_read(&self, group: crate::groups::GroupId, reader: String, up_to: crate::groups::DataId) {
        self.take_read(&conversation(group), reader, super::groups::data_id(up_to)).await;
    }
}
