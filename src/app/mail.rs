use std::sync::{Arc, Weak};

use super::{App, StorageKind, keys};
use crate::{Error, MailKept};

impl App {
    pub(super) async fn start_mail(self: &Arc<Self>) -> Result<(), Error> {
        let kept = match self.ground.store.get(keys::MAIL).await? {
            Some(bytes) => Some(MailKept::from_bytes(&bytes).ok_or_else(|| Error::Storage("v1/mail does not read".into()))?),
            None => None,
        };
        self.node.start_mail(kept);
        let mut changes = self.node.mail_kept();
        changes.borrow_and_update();
        self.spawn(keep_mail(Arc::downgrade(self), changes));
        let mut status = self.node.mail_changes();
        let events = self.ground.events.clone();
        self.spawn(async move {
            while status.changed().await.is_ok() {
                let status = status.borrow_and_update().clone();
                events.event(super::BurrowEvent::MailChanged { status });
            }
        });
        Ok(())
    }
}

async fn keep_mail(me: Weak<App>, mut changes: tokio::sync::watch::Receiver<Option<MailKept>>) {
    while changes.changed().await.is_ok() {
        let Some(me) = me.upgrade() else { return };
        let kept = changes.borrow_and_update().clone();
        if let Some(kept) = kept {
            me.ground.store.later(keys::MAIL, kept.to_bytes(), StorageKind::Secret);
        }
    }
}
