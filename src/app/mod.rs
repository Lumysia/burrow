use std::sync::{Arc, Mutex};

use tokio::task::JoinSet;

mod circle;
mod devices;
mod edits;
mod events;
mod group_sync;
mod groups;
mod history;
mod inbox;
mod mail;
mod moments;
mod profiles;
mod reads;
mod rooms;
mod spam;
mod storage;

pub(crate) use circle::person;
pub use circle::{DeviceInfo, FriendInfo, Me, RequestInfo, SentRequest};
pub use devices::BurrowLinkUi;
pub use events::{BurrowEvent, BurrowEvents};
pub use groups::{GroupInfo, GroupMemberInfo};
pub use inbox::{Conversation, InboxEntry, InboxEntryKind, ReadMark, Retention};
pub use moments::{MomentAudience, MomentComment, MomentInfo};
pub use profiles::Profile;
pub use spam::{CodeMatch, InviteInfo, MarkInfo};
pub use storage::{BurrowStorage, FolderStorage, MemoryStorage, StorageError, StorageKind};

use storage::{Store, keys};

use crate::{Circle, Device, DeviceEntry, Error, Identity, Node, Saved, Settings};

pub struct Config {
    pub scheme: String,
    pub settings: Settings,
    pub retention: Retention,
    pub prefetch: u64,
}

impl Default for Config {
    fn default() -> Self {
        Self { scheme: "burrow".into(), settings: Settings::default(), retention: Retention::default(), prefetch: 0 }
    }
}

pub(crate) struct Ground {
    store: Arc<Store>,
    events: events::Emitter,
    config: Config,
    device: Device,
}

pub enum Opening {
    Ready(Arc<App>),
    NeedsSetup(Arc<Setup>),
}

pub struct Setup {
    ground: Mutex<Option<Ground>>,
}

pub struct App {
    ground: Ground,
    node: Arc<Node>,
    identity: Mutex<Option<Identity>>,
    inbox: inbox::Inbox,
    profiles: Mutex<profiles::Profiles>,
    room: tokio::sync::Mutex<Option<Arc<crate::Room>>>,
    groups: tokio::sync::Mutex<groups::Groups>,
    moments: tokio::sync::Mutex<moments::Moments>,
    group_quiet: groups::Quiet,
    presences: Mutex<std::collections::HashMap<String, std::collections::HashMap<String, crate::Presence>>>,
    history: history::Gathering,
    reading: reads::Reading,
    seen: Mutex<std::collections::BTreeMap<String, u64>>,
    tasks: Mutex<JoinSet<()>>,
}

pub async fn open(storage: Arc<dyn BurrowStorage>, events: Arc<dyn BurrowEvents>, config: Config) -> Result<Opening, Error> {
    let store = Store::new(storage);
    let device = match store.get(keys::DEVICE).await? {
        Some(bytes) => Device::from_bytes(&bytes).map_err(|_| Error::Storage("the device secret does not read".into()))?,
        None if store.get(keys::STATE).await?.is_some() => {
            return Err(Error::Storage(
                "this device has a saved state but no device key; not starting. Restore the key, or start empty and link anew".into(),
            ));
        }
        None => {
            let device = Device::generate();
            store.now(keys::DEVICE, device.to_bytes(), StorageKind::Secret).await?;
            device
        }
    };
    let ground = Ground { store, events: events::Emitter::new(events), config, device };
    match ground.saved().await? {
        Some(saved) if saved.list.is_some() => Ok(Opening::Ready(App::start(ground, saved).await?)),
        _ => Ok(Opening::NeedsSetup(Arc::new(Setup { ground: Mutex::new(Some(ground)) }))),
    }
}

pub fn stored_state(storage: &dyn BurrowStorage) -> Result<Option<Saved>, Error> {
    match storage.get(keys::STATE.into())? {
        None => Ok(None),
        Some(bytes) => Saved::from_bytes(&bytes).map(Some).map_err(|_| Error::Storage("the saved state does not read".into())),
    }
}

impl Ground {
    async fn saved(&self) -> Result<Option<Saved>, Error> {
        match self.store.get(keys::STATE).await? {
            None => Ok(None),
            Some(bytes) => Saved::from_bytes(&bytes).map(Some).map_err(|_| {
                Error::Storage("the saved state does not read; not starting, so nothing is overwritten. Restore it from a backup".into())
            }),
        }
    }

    fn entry(&self, label: String) -> DeviceEntry {
        DeviceEntry { device: self.device.public(), label, added: crate::now() }
    }

    async fn save_state(&self, saved: &Saved) -> Result<(), Error> {
        self.store.now(keys::STATE, saved.to_bytes(), StorageKind::State).await
    }

    async fn keep_root(&self, identity: &Identity) -> Result<(), Error> {
        self.store.now(keys::ROOT, identity.root().to_vec(), StorageKind::Secret).await
    }
}

impl Setup {
    pub(crate) fn take(&self) -> Result<Ground, Error> {
        self.ground.lock().expect("setup").take().ok_or_else(|| Error::Refused("this setup was already used".into()))
    }

    pub(crate) fn give_back(&self, ground: Ground) {
        *self.ground.lock().expect("setup") = Some(ground);
    }

    pub async fn create(&self, label: String, keep_root: bool) -> Result<(Arc<App>, String), Error> {
        let ground = self.take()?;
        let identity = Identity::generate();
        let saved = Saved::new(Some(identity.list(vec![ground.entry(label)])), Circle::default());
        let written = async {
            if keep_root {
                ground.keep_root(&identity).await?;
            }
            ground.save_state(&saved).await
        };
        if let Err(error) = written.await {
            self.give_back(ground);
            return Err(error);
        }
        Ok((App::start(ground, saved).await?, identity.recovery_phrase()))
    }

    pub async fn recover(&self, phrase: &str, label: String) -> Result<(Arc<App>, String), Error> {
        let old =
            Identity::from_recovery_phrase(phrase).ok_or_else(|| Error::Refused("those are not the words of a recovery phrase".into()))?;
        let ground = self.take()?;
        let fresh = Identity::generate();
        let saved = crate::recovered(&old, &fresh, ground.entry(label));
        let written = async {
            ground.keep_root(&fresh).await?;
            ground.save_state(&saved).await
        };
        if let Err(error) = written.await {
            self.give_back(ground);
            return Err(error);
        }
        Ok((App::start(ground, saved).await?, fresh.recovery_phrase()))
    }
}

impl App {
    async fn start(ground: Ground, saved: Saved) -> Result<Arc<Self>, Error> {
        let node = Node::start(&ground.device, saved, &ground.config.settings).await?;
        Self::around(ground, node).await
    }

    pub(crate) async fn around(ground: Ground, node: Arc<Node>) -> Result<Arc<Self>, Error> {
        let identity = match ground.store.get(keys::ROOT).await? {
            Some(bytes) => {
                let root: [u8; 32] = bytes.try_into().map_err(|_| Error::Storage("the root does not read".into()))?;
                Some(Identity::from_root(&root))
            }
            None => None,
        };
        let inbox = inbox::Inbox::open(ground.store.clone(), ground.config.retention).await?;
        let profiles = profiles::Profiles::load(&ground.store).await?;
        let groups = groups::Groups::load(&ground.store, &ground.device).await?;
        let moments = moments::Moments::load(&ground.store).await?;
        let seen: std::collections::BTreeMap<String, u64> = match ground.store.get(keys::SEEN).await? {
            Some(bytes) => crate::strict(&bytes).ok_or_else(|| Error::Storage("v1/seen does not read".into()))?,
            None => std::collections::BTreeMap::new(),
        };
        node.saw(seen.iter().filter_map(|(device, at)| Some((iroh::EndpointId::from_z32(device).ok()?, *at))).collect());
        let burrow = Arc::new(Self {
            ground,
            node,
            identity: Mutex::new(None),
            inbox,
            profiles: Mutex::new(profiles),
            room: tokio::sync::Mutex::new(None),
            groups: tokio::sync::Mutex::new(groups),
            moments: tokio::sync::Mutex::new(moments),
            group_quiet: groups::Quiet::default(),
            presences: Mutex::default(),
            history: history::Gathering::default(),
            reading: reads::Reading::default(),
            seen: Mutex::new(seen),
            tasks: Mutex::new(JoinSet::new()),
        });
        if let Some(identity) = identity {
            burrow.node.settle_probation(&identity).await;
            burrow.hold(identity);
        }
        burrow.run();
        burrow.start_mail().await?;
        burrow.start_groups().await;
        Ok(burrow)
    }

    pub(crate) fn hold(&self, identity: Identity) {
        if self.node.person() == Some(identity.id()) {
            self.node.hold_recovery_key(&identity);
        }
        *self.identity.lock().expect("identity") = Some(identity);
    }

    pub(crate) fn spawn(&self, task: impl Future<Output = ()> + Send + 'static) {
        self.tasks.lock().expect("tasks").spawn(task);
    }

    fn run(self: &Arc<Self>) {
        let me = Arc::downgrade(self);
        let store = self.ground.store.clone();
        let events = self.ground.events.clone();
        self.spawn(store.settle(move |error| events.event(BurrowEvent::Trouble { reason: error.to_string() })));
        self.spawn(Self::keep_saving(me.clone(), self.node.clone()));
        self.spawn(Self::upkeep(me.clone()));
        self.spawn(events::pump(me.clone(), self.node.clone()));
        self.spawn(group_sync::pump(me.clone(), self.node.clone()));
        self.spawn(history::meet_own_devices(me.clone(), self.node.clone()));
        let rehost = self.clone();
        tokio::spawn(async move { rehost.host_again().await });
    }

    async fn keep_saving(me: std::sync::Weak<Self>, node: Arc<Node>) {
        let mut shown = node.own_list().map(|l| l.version());
        let mut removed = node.removed();
        let mut profile = node.own_profile();
        loop {
            let saved = node.next_saved().await;
            let Some(me) = me.upgrade() else { return };
            let now = node.own_profile();
            if now != profile {
                let (before, app) = (std::mem::replace(&mut profile, now), me.clone());
                tokio::spawn(async move { app.own_profile_changed(before).await });
            }
            me.ground.store.later(keys::STATE, saved.to_bytes(), StorageKind::State);
            let version = saved.list.as_ref().map(|l| l.version());
            if version != shown {
                shown = version;
                me.ground.events.event(BurrowEvent::Devices);
                me.keep_groups().await;
            }
            if node.removed() && !removed {
                removed = true;
                me.ground.events.event(BurrowEvent::ThisDeviceRemoved);
            }
        }
    }

    async fn upkeep(me: std::sync::Weak<Self>) {
        loop {
            let Some(burrow) = me.upgrade() else { return };
            burrow.node.catch_up().await;
            burrow.collect_letters().await;
            burrow.tell_profiles().await;
            burrow.keep_groups().await;
            burrow.prune_moments(crate::now()).await;
            match burrow.inbox.prune_all(crate::now()).await {
                Ok(dropped) => burrow.forget_attachments(dropped).await,
                Err(error) => burrow.trouble(error),
            }
            drop(burrow);
            tokio::time::sleep(UPKEEP).await;
        }
    }

    pub(crate) fn trouble(&self, error: Error) {
        self.ground.events.event(BurrowEvent::Trouble { reason: error.to_string() });
    }

    pub(crate) async fn forget_attachments(&self, attachments: Vec<crate::Attachment>) {
        if attachments.is_empty() {
            return;
        }
        let hashes: std::collections::HashSet<Vec<u8>> = attachments.iter().map(|a| a.hash.clone()).collect();
        let Ok(mut named) = self.inbox.named(&hashes).await else { return };
        named.extend(self.moments.lock().await.named(&hashes));
        for attachment in attachments.into_iter().filter(|a| !named.contains(&a.hash)) {
            let _ = self.node.forget_attachment(&attachment).await;
        }
    }

    pub async fn catch_up(&self) {
        self.node.catch_up().await;
        self.collect_letters().await;
        self.tell_profiles().await;
        self.sync_groups().await;
    }

    pub fn network(&self) -> &Arc<Node> {
        &self.node
    }

    pub fn identity(&self) -> Option<Identity> {
        self.identity.lock().expect("identity").as_ref().map(|i| Identity::from_root(i.root()))
    }

    pub fn scheme(&self) -> &str {
        &self.ground.config.scheme
    }

    pub async fn flush(&self) -> Result<(), Error> {
        self.ground.store.later(keys::STATE, self.node.saved().to_bytes(), StorageKind::State);
        self.ground.store.flush().await
    }

    pub async fn save_now(&self) -> Result<(), Error> {
        self.ground.save_state(&self.node.saved()).await
    }

    pub async fn forget_this_device(&self) -> Result<(), Error> {
        let list = self.node.own_list();
        if self.holds_root() && list.is_some_and(|l| l.devices().len() > 1) {
            return Err(Error::Refused(
                "this device is the keeper; hand the keeper role to another device first (link it with the keeper role)".into(),
            ));
        }
        let mut tasks = std::mem::take(&mut *self.tasks.lock().expect("tasks"));
        tasks.abort_all();
        while tasks.join_next().await.is_some() {}
        self.room.lock().await.take();
        self.node.close().await;
        self.ground.store.clear().await?;
        if let Some(data) = &self.ground.config.settings.data {
            match std::fs::remove_dir_all(data.join("blobs")) {
                Err(error) if error.kind() != std::io::ErrorKind::NotFound => return Err(Error::Io(error)),
                _ => {}
            }
        }
        Ok(())
    }

    pub async fn close(&self) -> Result<(), Error> {
        self.devices();
        let _ = self.flush().await;
        let mut tasks = std::mem::take(&mut *self.tasks.lock().expect("tasks"));
        tasks.abort_all();
        while tasks.join_next().await.is_some() {}
        self.room.lock().await.take();
        let flushed = self.flush().await;
        self.node.close().await;
        flushed
    }
}

const UPKEEP: std::time::Duration = std::time::Duration::from_secs(15 * 60);
