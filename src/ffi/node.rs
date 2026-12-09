use std::sync::Arc;

use super::{BurrowDevice, BurrowDeviceList, BurrowError, BurrowIdentity};
use crate::{Circle, Invite, Message, Node, PersonId, Relays, Settings, session::Peer};

#[derive(uniffi::Object)]
pub struct BurrowNode {
    pub(crate) node: Arc<Node>,
}

impl BurrowNode {
    fn enter(&self) -> tokio::runtime::EnterGuard<'_> {
        self.node.enter()
    }
}

#[derive(uniffi::Record)]
pub struct BurrowPeer {
    pub person: String,
    pub device: String,
}

impl From<&Peer> for BurrowPeer {
    fn from(peer: &Peer) -> Self {
        Self { person: peer.person().map(|p| p.to_text()).unwrap_or_default(), device: peer.device.endpoint.to_z32() }
    }
}

#[derive(uniffi::Record)]
pub struct BurrowMessage {
    pub from: BurrowPeer,
    pub message: Message,
}

#[derive(uniffi::Record)]
pub struct BurrowLetter {
    pub id: Vec<u8>,
    pub from: String,
    pub sent: u64,
    pub body: Vec<u8>,
}

#[derive(uniffi::Record)]
pub struct BurrowFriend {
    pub person: String,
    pub name: String,
    pub devices: Vec<String>,
}

#[derive(uniffi::Record)]
pub struct BurrowNetwork {
    #[uniffi(default = None)]
    pub relays: Option<Vec<String>>,
    #[uniffi(default = [])]
    pub extra_relays: Vec<String>,
    #[uniffi(default = None)]
    pub proxy: Option<String>,
    #[uniffi(default = None)]
    pub nostr: Option<Vec<String>>,
    #[uniffi(default = None)]
    pub pkarr: Option<Vec<String>>,
    #[uniffi(default = true)]
    pub lan: bool,
    #[uniffi(default = None)]
    pub mail_relays: Option<Vec<String>>,
}

impl BurrowNetwork {
    pub(crate) fn apply(&self, settings: &mut Settings) -> Result<(), BurrowError> {
        settings.relays = match &self.relays {
            None if self.extra_relays.is_empty() => Relays::Public,
            None => Relays::Also(self.extra_relays.clone()),
            Some(urls) if urls.is_empty() => Relays::None,
            Some(urls) => Relays::Own(urls.clone()),
        };
        (settings.proxy, settings.direct_too) = crate::Proxy::pick(self.proxy.as_deref())?;
        settings.nostr = match &self.nostr {
            None => crate::NOSTR_RELAYS.iter().map(|url| url.to_string()).collect(),
            Some(urls) => urls.clone(),
        };
        settings.pkarr = self.pkarr.clone().unwrap_or_else(crate::default_pkarr_relays);
        settings.lan = self.lan;
        if let Some(relays) = &self.mail_relays {
            settings.mail_relays = relays.clone();
        }
        Ok(())
    }
}

#[derive(uniffi::Record)]
pub struct BurrowRequest {
    pub person: String,
    pub name: String,
}

fn person(id: &str) -> Result<PersonId, BurrowError> {
    PersonId::from_text(id).ok_or_else(|| BurrowError::Key(id.into()))
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowNode {
    #[uniffi::constructor]
    pub async fn start(
        device: Arc<BurrowDevice>,
        list: Option<Arc<BurrowDeviceList>>,
        saved: Option<Vec<u8>>,
        network: BurrowNetwork,
        data: Option<String>,
        storage: Option<u64>,
    ) -> Result<Arc<Self>, BurrowError> {
        let saved = match (saved, list) {
            (Some(bytes), None) => crate::Saved::from_bytes(&bytes).map_err(|e| BurrowError::Key(e.to_string()))?,
            (None, list) => crate::Saved::new(list.map(|l| l.list.clone()), Circle::default()),
            (Some(_), Some(_)) => return Err(BurrowError::Key("a list only on the first start, the saved state after".into())),
        };
        let mut settings = Settings { data: data.map(Into::into), storage, ..Settings::default() };
        network.apply(&mut settings)?;
        let node = Node::start(&device.device, saved, &settings).await?;
        Ok(Arc::new(Self { node }))
    }

    pub fn saved(&self) -> Vec<u8> {
        let _runtime = self.enter();
        self.node.saved().to_bytes()
    }

    pub async fn next_saved(&self) -> Vec<u8> {
        self.node.next_saved().await.to_bytes()
    }

    pub fn friends(&self) -> Vec<BurrowFriend> {
        let _runtime = self.enter();
        self.node
            .circle()
            .friends()
            .map(|(person, friend)| BurrowFriend {
                person: person.to_text(),
                name: friend.name.clone(),
                devices: friend.list.devices().iter().map(|d| d.device.endpoint.to_z32()).collect(),
            })
            .collect()
    }

    pub fn requests(&self) -> Vec<BurrowRequest> {
        let _runtime = self.enter();
        self.node.circle().requests().into_iter().map(|(person, name)| BurrowRequest { person: person.to_text(), name }).collect()
    }

    pub fn set_circle(&self, circle: Vec<u8>) -> Result<(), BurrowError> {
        let _runtime = self.enter();
        self.node.set_circle(Circle::from_bytes(&circle).map_err(|e| BurrowError::Key(e.to_string()))?);
        Ok(())
    }

    pub async fn confirm(&self, ids: Vec<Vec<u8>>) {
        self.node.confirm(&ids).await;
    }

    pub fn hold_recovery_key(&self, identity: Arc<BurrowIdentity>) {
        let _runtime = self.enter();
        self.node.hold_recovery_key(&identity.identity);
    }

    pub fn recovering(&self) -> bool {
        let _runtime = self.enter();
        self.node.recovering()
    }

    pub fn is_keeper(&self) -> bool {
        let _runtime = self.enter();
        self.node.is_keeper()
    }

    pub fn removed(&self) -> bool {
        let _runtime = self.enter();
        self.node.removed()
    }

    pub fn own_list(&self) -> Option<Arc<BurrowDeviceList>> {
        let _runtime = self.enter();
        self.node.own_list().map(|list| Arc::new(BurrowDeviceList { list }))
    }

    pub async fn set_list(&self, list: Arc<BurrowDeviceList>) -> Result<(), BurrowError> {
        Ok(self.node.set_list(list.list.clone()).await?)
    }

    pub async fn roll_over(&self, from: Arc<BurrowIdentity>, to: Arc<BurrowIdentity>) -> Result<Arc<BurrowDeviceList>, BurrowError> {
        let devices = self.node.own_list().map(|l| l.devices().to_vec()).unwrap_or_default();
        let list = self.node.roll_over(&from.identity, &to.identity, devices).await?;
        Ok(Arc::new(BurrowDeviceList { list }))
    }

    pub fn invite(&self, scheme: String) -> Option<String> {
        let _runtime = self.enter();
        self.node.invite().map(|invite| invite.link(&scheme))
    }

    pub async fn request(&self, invite: String, name: String) -> Result<(), BurrowError> {
        let invite = Invite::read(&invite).ok_or_else(|| BurrowError::Key("not an invite".into()))?;
        Ok(self.node.request(&invite, name).await?)
    }

    pub async fn post(&self, person: String, body: Vec<u8>) -> Result<(), BurrowError> {
        Ok(self.node.post(self::person(&person)?, &body).await?)
    }

    pub async fn send_direct(
        &self,
        person: String,
        text: String,
        reply_to: Option<Vec<u8>>,
        attachments: Vec<crate::Attachment>,
    ) -> Result<Vec<u8>, BurrowError> {
        let reply_to = match reply_to {
            Some(id) => Some(<[u8; 16]>::try_from(id.as_slice()).map_err(|_| BurrowError::Key("not a message id".into()))?),
            None => None,
        };
        Ok(self.node.send_direct(self::person(&person)?, &text, reply_to, attachments).await?.to_vec())
    }

    pub async fn attach(&self, bytes: Vec<u8>, name: String, mime: String) -> Result<crate::Attachment, BurrowError> {
        Ok(self.node.attach(bytes, name, mime).await?)
    }

    pub async fn fetch_attachment(&self, from: String, attachment: crate::Attachment) -> Result<Vec<u8>, BurrowError> {
        Ok(self.node.fetch_attachment(self::person(&from)?, &attachment).await?)
    }

    pub async fn attach_file(
        &self,
        path: String,
        name: String,
        mime: String,
        progress: Option<Arc<dyn BurrowProgress>>,
    ) -> Result<crate::Attachment, BurrowError> {
        Ok(self.node.attach_file(path.as_ref(), name, mime, progress.map(watch)).await?)
    }

    pub async fn fetch_attachment_to(
        &self,
        from: String,
        attachment: crate::Attachment,
        path: String,
        progress: Option<Arc<dyn BurrowProgress>>,
    ) -> Result<(), BurrowError> {
        Ok(self.node.fetch_attachment_to(self::person(&from)?, &attachment, path.as_ref(), progress.map(watch)).await?)
    }

    pub async fn forget_attachment(&self, attachment: crate::Attachment) -> Result<(), BurrowError> {
        Ok(self.node.forget_attachment(&attachment).await?)
    }

    pub async fn set_push(&self, targets: Vec<crate::PushTarget>) -> Result<(), BurrowError> {
        Ok(self.node.set_push(targets).await?)
    }

    pub async fn catch_up(&self) {
        self.node.catch_up().await;
    }

    pub fn set_seeding(&self, policy: crate::SeedPolicy) {
        let _runtime = self.enter();
        self.node.set_seeding(policy);
    }

    pub fn seeding(&self) -> crate::SeedPolicy {
        let _runtime = self.enter();
        self.node.seeding()
    }

    pub async fn storage_used(&self) -> Result<u64, BurrowError> {
        Ok(self.node.storage_used().await?)
    }

    pub async fn set_storage_cap(&self, cap: Option<u64>) -> Result<(), BurrowError> {
        Ok(self.node.set_storage_cap(cap).await?)
    }

    pub async fn collect(&self) -> Vec<BurrowLetter> {
        let letters = self.node.collect().await;
        letters
            .into_iter()
            .map(|(from, id, l)| BurrowLetter { id: id.to_vec(), from: from.to_text(), sent: l.sent, body: l.body })
            .collect()
    }

    pub async fn publish_room(&self, topic: String, passphrase: String) -> Result<(), BurrowError> {
        let key = super::stretched(topic, passphrase).await?;
        Ok(self.node.publish_room(&key).await?)
    }

    pub async fn find_room(&self, topic: String, passphrase: String) -> Option<String> {
        let key = super::stretched(topic, passphrase).await.ok()?;
        self.node.find_room(&key).await.map(|id| id.to_z32())
    }

    pub async fn accept(&self, person: String, name: String) -> Result<(), BurrowError> {
        Ok(self.node.accept(self::person(&person)?, name).await?)
    }

    pub async fn decline(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.node.decline(self::person(&person)?).await?)
    }

    pub async fn remove(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.node.remove(self::person(&person)?).await?)
    }

    pub async fn send(&self, person: String, message: Message) -> Result<(), BurrowError> {
        Ok(self.node.send(self::person(&person)?, &message).await?)
    }

    pub async fn next_message(&self) -> Option<BurrowMessage> {
        let (from, message) = self.node.next_message().await?;
        Some(BurrowMessage { from: BurrowPeer::from(&from), message })
    }

    pub async fn close(&self) {
        self.node.close().await;
    }
}

#[uniffi::export(with_foreign)]
pub trait BurrowProgress: Send + Sync {
    fn progress(&self, done: u64, total: u64);
}

pub(super) fn watch(progress: Arc<dyn BurrowProgress>) -> crate::Progress {
    Arc::new(move |done, total| progress.progress(done, total))
}
