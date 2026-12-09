use std::sync::Arc;

use super::{
    BurrowError, BurrowNode, BurrowRoom, endpoint,
    node::{BurrowNetwork, BurrowProgress, watch},
    room::secret,
};
use crate::{
    Attachment, PushTarget, SeedPolicy, Settings,
    app::{
        self, App, BurrowEvents, BurrowLinkUi, BurrowStorage, CodeMatch, Config, Conversation, DeviceInfo, FriendInfo, GroupInfo,
        GroupMemberInfo, InboxEntry, InviteInfo, MarkInfo, Me, MomentAudience, MomentInfo, Profile, RequestInfo, Retention, Setup,
    },
    groups::Role,
};

#[derive(uniffi::Record)]
pub struct BurrowConfig {
    #[uniffi(default = "burrow")]
    pub scheme: String,
    #[uniffi(default)]
    pub network: BurrowNetwork,
    #[uniffi(default = None)]
    pub data: Option<String>,
    #[uniffi(default = None)]
    pub storage_cap: Option<u64>,
    #[uniffi(default = None)]
    pub keep_days: Option<u32>,
    #[uniffi(default = None)]
    pub keep_per_conversation: Option<u64>,
    #[uniffi(default = 0)]
    pub prefetch: u64,
}

impl BurrowConfig {
    fn config(self) -> Result<Config, BurrowError> {
        let mut settings = Settings { data: self.data.map(Into::into), storage: self.storage_cap, ..Settings::default() };
        self.network.apply(&mut settings)?;
        Ok(Config {
            scheme: self.scheme,
            settings,
            retention: Retention { days: self.keep_days, per_conversation: self.keep_per_conversation },
            prefetch: self.prefetch,
        })
    }
}

#[derive(uniffi::Object)]
pub struct Burrow {
    pub(super) app: Arc<App>,
}

#[derive(uniffi::Object)]
pub struct BurrowSetup {
    setup: Arc<Setup>,
}

#[derive(uniffi::Enum)]
pub enum BurrowOpening {
    Ready { burrow: Arc<Burrow> },
    NeedsSetup { setup: Arc<BurrowSetup> },
}

#[derive(uniffi::Record)]
pub struct BurrowSetupDone {
    pub burrow: Arc<Burrow>,
    pub recovery_phrase: String,
}

pub(super) fn wrap(app: Arc<App>) -> Arc<Burrow> {
    Arc::new(Burrow { app })
}

impl Burrow {
    pub(super) fn enter(&self) -> tokio::runtime::EnterGuard<'_> {
        self.app.network().enter()
    }
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn open_burrow(
    storage: Arc<dyn BurrowStorage>,
    events: Arc<dyn BurrowEvents>,
    config: BurrowConfig,
) -> Result<BurrowOpening, BurrowError> {
    Ok(match app::open(storage, events, config.config()?).await? {
        app::Opening::Ready(app) => BurrowOpening::Ready { burrow: wrap(app) },
        app::Opening::NeedsSetup(setup) => BurrowOpening::NeedsSetup { setup: Arc::new(BurrowSetup { setup }) },
    })
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowSetup {
    pub async fn create(&self, label: String) -> Result<BurrowSetupDone, BurrowError> {
        let (app, recovery_phrase) = self.setup.create(label, true).await?;
        Ok(BurrowSetupDone { burrow: wrap(app), recovery_phrase })
    }

    pub async fn recover(&self, phrase: String, label: String) -> Result<BurrowSetupDone, BurrowError> {
        let (app, recovery_phrase) = self.setup.recover(&phrase, label).await?;
        Ok(BurrowSetupDone { burrow: wrap(app), recovery_phrase })
    }

    pub async fn link_this_device(&self, ui: Arc<dyn BurrowLinkUi>) -> Result<Arc<Burrow>, BurrowError> {
        Ok(wrap(self.setup.link_this_device(ui).await?))
    }
}

fn id16(id: &[u8]) -> Result<Vec<u8>, BurrowError> {
    if id.len() != 16 {
        return Err(BurrowError::Key("not a message id".into()));
    }
    Ok(id.to_vec())
}

#[uniffi::export(async_runtime = "tokio")]
impl Burrow {
    pub fn me(&self) -> Result<Me, BurrowError> {
        let _runtime = self.enter();
        Ok(self.app.me()?)
    }

    pub fn friends(&self) -> Vec<FriendInfo> {
        let _runtime = self.enter();
        self.app.friends()
    }

    pub fn requests(&self) -> Vec<RequestInfo> {
        let _runtime = self.enter();
        self.app.requests()
    }

    pub fn sent_requests(&self) -> Vec<crate::app::SentRequest> {
        let _runtime = self.enter();
        self.app.sent_requests()
    }

    #[uniffi::method(default(friends = None))]
    pub fn set_presence(&self, presence: crate::Presence, friends: Option<crate::Presence>) -> Result<(), BurrowError> {
        let _runtime = self.enter();
        Ok(self.app.set_presence(presence, friends)?)
    }

    pub async fn forget_this_device(&self) -> Result<(), BurrowError> {
        Ok(self.app.forget_this_device().await?)
    }

    pub fn devices(&self) -> Vec<DeviceInfo> {
        let _runtime = self.enter();
        self.app.devices()
    }

    pub fn invite(&self) -> Result<String, BurrowError> {
        let _runtime = self.enter();
        Ok(self.app.invite()?)
    }

    pub async fn new_invite(&self, uses: Option<u32>, days: Option<u32>) -> Result<InviteInfo, BurrowError> {
        Ok(self.app.new_invite(uses, days).await?)
    }

    pub fn invites(&self) -> Vec<InviteInfo> {
        let _runtime = self.enter();
        self.app.invites()
    }

    pub async fn revoke_invite(&self, id: String) -> Result<(), BurrowError> {
        Ok(self.app.revoke_invite(&id).await?)
    }

    pub async fn block(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.app.block(&person).await?)
    }

    pub async fn unblock(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.app.unblock(&person).await?)
    }

    pub async fn mute(&self, person: String, muted: bool) -> Result<(), BurrowError> {
        Ok(self.app.mute(&person, muted).await?)
    }

    pub fn blocked(&self) -> Vec<MarkInfo> {
        let _runtime = self.enter();
        self.app.marks()
    }

    pub async fn find_by_code(&self, code: String) -> Result<CodeMatch, BurrowError> {
        Ok(self.app.find_by_code(&code).await?)
    }

    pub async fn request(&self, invite: String) -> Result<String, BurrowError> {
        Ok(self.app.request(&invite).await?)
    }

    pub async fn accept(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.app.accept(&person).await?)
    }

    pub fn rename_friend(&self, person: String, name: String) -> Result<(), BurrowError> {
        let _runtime = self.enter();
        Ok(self.app.rename_friend(&person, name)?)
    }

    pub async fn decline(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.app.decline(&person).await?)
    }

    pub async fn remove(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.app.remove(&person).await?)
    }

    pub async fn send(
        &self,
        person: String,
        text: String,
        attachments: Vec<Attachment>,
        reply_to: Option<Vec<u8>>,
    ) -> Result<InboxEntry, BurrowError> {
        let reply_to = reply_to.as_deref().map(id16).transpose()?;
        Ok(self.app.send(&person, text, reply_to, attachments).await?)
    }

    pub async fn post(&self, person: String, text: String) -> Result<InboxEntry, BurrowError> {
        Ok(self.app.post(&person, text).await?)
    }

    pub async fn attach_file(
        &self,
        path: String,
        name: String,
        mime: String,
        progress: Option<Arc<dyn BurrowProgress>>,
    ) -> Result<Attachment, BurrowError> {
        Ok(self.app.network().attach_file(path.as_ref(), name, mime, progress.map(watch)).await?)
    }

    pub async fn attach(&self, bytes: Vec<u8>, name: String, mime: String) -> Result<Attachment, BurrowError> {
        Ok(self.app.network().attach(bytes, name, mime).await?)
    }

    pub async fn fetch(
        &self,
        person: String,
        attachment: Attachment,
        path: String,
        progress: Option<Arc<dyn BurrowProgress>>,
    ) -> Result<(), BurrowError> {
        let from = app::person(&person)?;
        Ok(self.app.network().fetch_attachment_to(from, &attachment, path.as_ref(), progress.map(watch)).await?)
    }

    pub async fn conversations(&self) -> Result<Vec<Conversation>, BurrowError> {
        Ok(self.app.conversations().await?)
    }

    pub async fn messages(&self, person: String, before: Option<u64>, limit: u32) -> Result<Vec<InboxEntry>, BurrowError> {
        Ok(self.app.messages(&person, before, limit).await?)
    }

    pub async fn mark_read(&self, person: String, up_to: u64) {
        self.app.mark_read(&person, up_to).await;
    }

    pub async fn edit_message(&self, conversation: String, id: Vec<u8>, text: String) -> Result<InboxEntry, BurrowError> {
        Ok(self.app.edit_message(&conversation, &id, text).await?)
    }

    pub async fn delete_for_everyone(&self, conversation: String, id: Vec<u8>) -> Result<(), BurrowError> {
        Ok(self.app.delete_for_everyone(&conversation, &id).await?)
    }

    pub async fn delete_for_me(&self, conversation: String, ids: Vec<Vec<u8>>) -> Result<(), BurrowError> {
        Ok(self.app.delete_for_me(&conversation, ids).await?)
    }

    pub async fn read_receipts(&self) -> bool {
        self.app.read_receipts().await
    }

    pub async fn set_read_receipts(&self, on: bool) -> Result<(), BurrowError> {
        Ok(self.app.set_read_receipts(on).await?)
    }

    pub async fn clear_conversation(&self, conversation: String) -> Result<(), BurrowError> {
        Ok(self.app.clear_conversation(&conversation).await?)
    }

    pub async fn forget_conversation(&self, person: String) -> Result<(), BurrowError> {
        Ok(self.app.forget_conversation(&person).await?)
    }

    pub async fn set_profile(&self, name: String, fields: std::collections::HashMap<String, String>) -> Result<Profile, BurrowError> {
        Ok(self.app.set_profile(name, fields).await?)
    }

    pub async fn set_picture(&self, bytes: Option<Vec<u8>>) -> Result<Profile, BurrowError> {
        Ok(self.app.set_picture(bytes).await?)
    }

    pub fn set_friend_note(&self, person: String, key: String, value: Option<String>) -> Result<(), BurrowError> {
        let _runtime = self.enter();
        Ok(self.app.set_friend_note(&person, &key, value)?)
    }

    pub async fn picture(&self, hash: Vec<u8>) -> Result<Option<Vec<u8>>, BurrowError> {
        Ok(self.app.picture(&hash).await?)
    }

    #[uniffi::method(default(color = None))]
    pub async fn add_device(
        &self,
        code: String,
        label: String,
        as_keeper: bool,
        ui: Arc<dyn BurrowLinkUi>,
        color: Option<String>,
    ) -> Result<(), BurrowError> {
        self.app.add_device(&code, label, color, as_keeper, ui).await?;
        Ok(())
    }

    pub async fn remove_device(&self, device: String) -> Result<(), BurrowError> {
        self.app.remove_device(&device).await?;
        Ok(())
    }

    pub fn set_device_color(&self, device: String, color: Option<String>) -> Result<(), BurrowError> {
        let _runtime = self.enter();
        Ok(self.app.set_device_color(&device, color)?)
    }

    pub async fn rename_device(&self, device: String, label: String) -> Result<(), BurrowError> {
        let _runtime = self.enter();
        Ok(self.app.rename_device(&device, label)?)
    }

    pub async fn restore_root(&self, phrase: String) -> Result<(), BurrowError> {
        Ok(self.app.restore_root(&phrase).await?)
    }

    pub async fn room_host(&self, name: String, secret: Vec<u8>) -> Result<Arc<BurrowRoom>, BurrowError> {
        Ok(BurrowRoom::new(self.app.host_room(name, self::secret(secret)?).await?))
    }

    pub async fn room_join(&self, host: String, name: String, secret: Vec<u8>) -> Result<Arc<BurrowRoom>, BurrowError> {
        Ok(BurrowRoom::new(self.app.join_room(endpoint(&host)?, name, self::secret(secret)?).await?))
    }

    pub async fn room_leave(&self) -> bool {
        self.app.leave_room().await
    }

    pub async fn room(&self) -> Option<Arc<BurrowRoom>> {
        self.app.room().await.map(BurrowRoom::new)
    }

    pub async fn set_push(&self, targets: Vec<PushTarget>) -> Result<(), BurrowError> {
        Ok(self.app.network().set_push(targets).await?)
    }

    pub fn set_seeding(&self, policy: SeedPolicy) {
        let _runtime = self.enter();
        self.app.network().set_seeding(policy);
    }

    pub async fn storage_used(&self) -> Result<u64, BurrowError> {
        Ok(self.app.network().storage_used().await?)
    }

    pub async fn set_storage_cap(&self, cap: Option<u64>) -> Result<(), BurrowError> {
        Ok(self.app.network().set_storage_cap(cap).await?)
    }

    pub async fn catch_up(&self) {
        self.app.catch_up().await;
    }

    pub async fn set_network(&self, relays: Vec<String>, nostr: Vec<String>, pkarr: Vec<String>) -> Result<(), BurrowError> {
        let relays = if relays.is_empty() { crate::Relays::None } else { crate::Relays::Own(relays) };
        Ok(self.app.network().set_network(relays, nostr, pkarr).await?)
    }

    pub fn set_setting(&self, key: String, value: Option<String>) -> Result<(), BurrowError> {
        let _runtime = self.enter();
        Ok(self.app.set_setting(&key, value)?)
    }

    pub fn setting(&self, key: String) -> Option<String> {
        self.app.setting(&key)
    }

    pub async fn volunteer_mailbox(&self, limits: crate::MailboxLimits) -> Result<String, BurrowError> {
        Ok(self.app.network().volunteer_mailbox(limits).await?)
    }

    pub async fn volunteer_link(&self) -> Option<String> {
        self.app.network().volunteer_link().await
    }

    pub fn volunteering(&self) -> Option<crate::MailboxLimits> {
        let _runtime = self.enter();
        self.app.network().volunteering()
    }

    pub async fn stop_volunteering(&self) {
        self.app.network().stop_volunteering().await;
    }

    pub async fn add_mailbox(&self, link: String) -> Result<(), BurrowError> {
        Ok(self.app.network().add_mailbox(&link).await?)
    }

    pub async fn remove_mailbox(&self, link: String) -> Result<(), BurrowError> {
        Ok(self.app.network().remove_mailbox(&link).await?)
    }

    pub fn mailboxes(&self) -> Vec<String> {
        let _runtime = self.enter();
        self.app.network().mailboxes()
    }

    pub fn mail_settings(&self) -> crate::MailSettings {
        self.app.network().mail_settings()
    }

    pub async fn set_mail(&self, settings: crate::MailSettings) -> Result<(), BurrowError> {
        Ok(self.app.network().set_mail(settings).await?)
    }

    pub fn mail_status(&self) -> crate::MailStatus {
        self.app.network().mail_status()
    }

    pub async fn probe_relay(&self, url: String) -> crate::Probe {
        self.app.network().probe_relay(&url).await
    }

    pub async fn probe_board(&self, url: String) -> crate::Probe {
        self.app.network().probe_board(&url).await
    }

    pub async fn probe_pkarr_relay(&self, url: String) -> crate::Probe {
        self.app.network().probe_pkarr_relay(&url).await
    }

    pub async fn diagnose(&self) -> crate::node::Diagnosis {
        self.app.network().diagnose().await
    }

    pub fn node(&self) -> Arc<BurrowNode> {
        Arc::new(BurrowNode { node: self.app.network().clone() })
    }

    pub async fn groups(&self) -> Vec<GroupInfo> {
        self.app.groups().await
    }

    pub async fn group(&self, group: String) -> Result<GroupInfo, BurrowError> {
        Ok(self.app.group(&group).await?)
    }

    pub async fn group_members(&self, group: String) -> Result<Vec<GroupMemberInfo>, BurrowError> {
        Ok(self.app.group_members(&group).await?)
    }

    pub async fn create_group(&self, name: String, members: Vec<String>) -> Result<GroupInfo, BurrowError> {
        Ok(self.app.create_group(name, members).await?)
    }

    pub async fn add_to_group(&self, group: String, person: String, role: Role) -> Result<(), BurrowError> {
        Ok(self.app.add_to_group(&group, &person, role).await?)
    }

    pub async fn remove_from_group(&self, group: String, person: String) -> Result<(), BurrowError> {
        Ok(self.app.remove_from_group(&group, &person).await?)
    }

    pub async fn set_group_role(&self, group: String, person: String, role: Role) -> Result<(), BurrowError> {
        Ok(self.app.set_group_role(&group, &person, role).await?)
    }

    pub async fn leave_group(&self, group: String) -> Result<(), BurrowError> {
        Ok(self.app.leave_group(&group).await?)
    }

    pub async fn rename_group(&self, group: String, name: String) -> Result<(), BurrowError> {
        Ok(self.app.rename_group(&group, name).await?)
    }

    pub async fn send_to_group(
        &self,
        group: String,
        text: String,
        attachments: Vec<Attachment>,
        reply_to: Option<Vec<u8>>,
    ) -> Result<InboxEntry, BurrowError> {
        Ok(self.app.send_to_group(&group, text, reply_to, attachments).await?)
    }

    pub async fn moments(&self, before: Option<u64>, limit: u32) -> Vec<MomentInfo> {
        self.app.moments(before, limit).await
    }

    pub async fn post_moment(
        &self,
        text: String,
        attachments: Vec<Attachment>,
        audience: MomentAudience,
    ) -> Result<MomentInfo, BurrowError> {
        Ok(self.app.post_moment(text, attachments, audience).await?)
    }

    pub async fn comment_moment(&self, moment: Vec<u8>, text: String) -> Result<(), BurrowError> {
        Ok(self.app.comment_moment(moment, text).await?)
    }

    pub async fn like_moment(&self, moment: Vec<u8>, liked: bool) -> Result<(), BurrowError> {
        Ok(self.app.like_moment(moment, liked).await?)
    }

    pub async fn delete_moment(&self, moment: Vec<u8>) -> Result<(), BurrowError> {
        Ok(self.app.delete_moment(moment).await?)
    }

    pub async fn close(&self) -> Result<(), BurrowError> {
        Ok(self.app.close().await?)
    }
}
