use std::{
    collections::BTreeSet,
    sync::{Weak, atomic::Ordering},
};

use super::*;
use crate::{
    Item,
    mail::{Budget, Failure, Imap, MAX_ITEMS, MAX_PAYLOAD, MailAccount, MailEntry, MailKept, MailSettings, MailState, MailStatus},
};

const MAIL_AFTER: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 10 });
const RENEW: Duration = Duration::from_secs(20 * 60);
const POLL: Duration = Duration::from_secs(5 * 60);
const BACKOFF: Duration = Duration::from_secs(30);
const MAX_BACKOFF: Duration = Duration::from_secs(15 * 60);
const PROBE: Duration = Duration::from_secs(8);

#[derive(Default)]
pub(super) struct MailPath {
    kept: tokio::sync::watch::Sender<Option<MailKept>>,
    status: tokio::sync::watch::Sender<MailStatus>,
    account: std::sync::Mutex<Option<MailAccount>>,
    wake: tokio::sync::Notify,
    pending: std::sync::Mutex<BTreeSet<EndpointId>>,
    own_mailed: std::sync::Mutex<std::collections::HashMap<EndpointId, [u8; 32]>>,
    scheduled: std::sync::atomic::AtomicBool,
    budget: std::sync::Mutex<Budget>,
    task: std::sync::Mutex<Option<tokio::task::AbortHandle>>,
    sending: Mutex<()>,
}

enum Ended {
    Off,
    Failed { note: String, was_ready: bool },
}

impl Node {
    pub fn start_mail(self: &Arc<Self>, kept: Option<MailKept>) {
        self.mail.kept.send_replace(Some(kept.unwrap_or_default()));
        self.restart_mail();
    }

    pub fn mail_kept(&self) -> tokio::sync::watch::Receiver<Option<MailKept>> {
        self.mail.kept.subscribe()
    }

    pub fn mail_settings(&self) -> MailSettings {
        let settings = self.mail.kept.borrow().clone().unwrap_or_default().settings(&self.settings().mail_relays);
        MailSettings { account: settings.account.as_ref().map(MailAccount::hidden), ..settings }
    }

    pub fn mail_status(&self) -> MailStatus {
        self.mail.status.borrow().clone()
    }

    pub fn mail_changes(&self) -> tokio::sync::watch::Receiver<MailStatus> {
        self.mail.status.subscribe()
    }

    pub async fn set_mail(self: &Arc<Self>, settings: MailSettings) -> Result<(), Error> {
        let mut kept = self.mail.kept.borrow().clone().ok_or_else(|| Error::Refused("email is not running on this device".into()))?;
        let before = kept.settings(&self.settings().mail_relays).account;
        let account = match settings.account {
            Some(account) => {
                let same = before.as_ref().filter(|b| b.address == account.address.to_lowercase() && b.login == account.login);
                let password = match (account.password.is_empty(), same) {
                    (true, Some(known)) => known.password.clone(),
                    _ => account.password.clone(),
                };
                Some(MailAccount { password, ..account }.checked()?)
            }
            None => None,
        };
        let relays: Vec<String> =
            settings.relays.iter().map(|r| r.trim().trim_end_matches('.').to_lowercase()).filter(|r| !r.is_empty()).collect();
        kept.settings = Some(MailSettings { on: settings.on, relays, account });
        self.mail.kept.send_replace(Some(kept));
        self.restart_mail();
        Ok(())
    }

    fn restart_mail(self: &Arc<Self>) {
        let task = tokio::spawn(mail_loop(Arc::downgrade(self))).abort_handle();
        if let Some(old) = self.mail.task.lock().expect("mail task").replace(task) {
            old.abort();
        }
    }

    pub(super) fn stop_mail(&self) {
        if let Some(task) = self.mail.task.lock().expect("mail task").take() {
            task.abort();
        }
    }

    fn mail_note(&self, state: MailState, note: impl Into<String>) {
        let address = self.mail.account.lock().expect("mail account").as_ref().map(|a| a.address.clone());
        let note = note.into();
        self.mail.status.send_if_modified(|status| {
            let changed = status.state != state || status.note != note || status.address != address;
            (status.state, status.note, status.address) = (state, note, address);
            changed
        });
    }

    async fn mail_round(self: &Arc<Self>) -> Ended {
        let Some(kept) = self.mail.kept.borrow().clone() else { return Ended::Off };
        let settings = kept.settings(&self.settings().mail_relays);
        if !settings.on {
            *self.mail.account.lock().expect("mail account") = None;
            self.tell_mail(None).await;
            return Ended::Off;
        }
        let failed = |note: String| Ended::Failed { note, was_ready: false };
        let created = settings.account.is_none();
        let account = match settings.account {
            Some(account) => account,
            None => match self.created_account(kept, &settings.relays).await {
                Ok(account) => account,
                Err(note) => return failed(note),
            },
        };
        *self.mail.account.lock().expect("mail account") = Some(account.clone());
        self.tell_mail(Some(&account.address)).await;
        self.mail_note(MailState::Starting, "");
        let route = self.settings().proxy;
        let mut session = match crate::mail::imap(&route, &account).await {
            Ok(session) => session,
            Err(Failure::Rejected(why)) if created => {
                self.mail.kept.send_modify(|kept| {
                    if let Some(kept) = kept {
                        kept.created = None;
                    }
                });
                return failed(format!("the created address no longer logs in ({why}); making a new one"));
            }
            Err(error) => return failed(error.to_string()),
        };
        let idle = match session.capabilities().await {
            Ok(capabilities) => capabilities.has_str("IDLE"),
            Err(error) => return failed(error.to_string()),
        };
        if let Err(error) = session.select("INBOX").await {
            return failed(error.to_string());
        }
        self.mail_note(MailState::Ready, "");
        let ended = self.serve_mailbox(session, idle).await;
        Ended::Failed { note: ended, was_ready: true }
    }

    async fn serve_mailbox(self: &Arc<Self>, mut session: Imap, idle: bool) -> String {
        loop {
            if let Err(error) = self.fetch_mail(&mut session).await {
                return error.to_string();
            }
            if !idle {
                tokio::select! {
                    _ = tokio::time::sleep(POLL) => {}
                    _ = self.mail.wake.notified() => {}
                }
                continue;
            }
            let mut waiting = session.idle();
            if let Err(error) = waiting.init().await {
                return error.to_string();
            }
            {
                let (heard, _stop) = waiting.wait_with_timeout(RENEW);
                tokio::select! {
                    _ = heard => {}
                    _ = self.mail.wake.notified() => {}
                    _ = tokio::time::sleep(RENEW) => {}
                }
            }
            session = match waiting.done().await {
                Ok(session) => session,
                Err(error) => return error.to_string(),
            };
        }
    }

    async fn created_account(&self, kept: MailKept, relays: &[String]) -> Result<MailAccount, String> {
        if let Some(created) = kept.created.filter(|c| relays.contains(&c.imap.host)) {
            return Ok(created);
        }
        let client = self.shared.pusher.web().ok_or("no web client")?;
        let mut order = relays.to_vec();
        let shuffle = crate::suite::random::<32>();
        order.sort_by_key(|relay| blake3::keyed_hash(&shuffle, relay.as_bytes()).as_bytes()[..8].to_vec());
        let mut last = "no chatmail relay is set".to_owned();
        for relay in order {
            match crate::mail::create(client, &relay).await {
                Ok(account) => {
                    self.mail.kept.send_modify(|kept| {
                        if let Some(kept) = kept {
                            kept.created = Some(account.clone());
                        }
                    });
                    return Ok(account);
                }
                Err(error) => last = error,
            }
        }
        Err(last)
    }

    async fn fetch_mail(&self, session: &mut Imap) -> Result<(), async_imap::error::Error> {
        while session.unsolicited_responses.try_recv().is_ok() {}
        let mut uids: Vec<u32> = session.uid_search("ALL").await?.into_iter().collect();
        if uids.is_empty() {
            return Ok(());
        }
        uids.sort_unstable();
        let all = uid_set(&uids);
        let heads: Vec<_> = session.uid_fetch(&all, "(UID RFC822.SIZE BODY.PEEK[HEADER])").await?.try_collect().await?;
        let circle = self.circle();
        let me = self.id();
        let ours = self.own_list();
        let known = |device: &EndpointId| {
            *device != me
                && (ours.as_ref().is_some_and(|l| l.find(device).is_some()) || circle.friends().any(|(_, f)| f.list.find(device).is_some()))
        };
        let wanted: Vec<u32> = heads
            .iter()
            .filter_map(|fetch| {
                let uid = fetch.uid?;
                let from = crate::mail::sender(fetch.header()?)?;
                circle.mail.device_of(&from, known)?;
                self.mail.budget.lock().expect("mail budget").take(&from, u64::from(fetch.size?), now()).then_some(uid)
            })
            .collect();
        let key = circle.mail.address(&me).map(|e| e.key);
        if let (false, Some(key)) = (wanted.is_empty(), key) {
            let bodies: Vec<_> = session.uid_fetch(uid_set(&wanted), "BODY.PEEK[]").await?.try_collect().await?;
            let items: Vec<Item> = bodies.iter().filter_map(|f| crate::mail::open(f.body()?, &key)).flatten().collect();
            if !items.is_empty() {
                self.mail.status.send_modify(|status| status.received = Some(now()));
                self.take_carried(items).await;
            }
        }
        let _: Vec<_> = session.uid_store(&all, "+FLAGS.SILENT (\\Deleted)").await?.try_collect().await?;
        let _: Vec<_> = session.expunge().await?.try_collect().await?;
        Ok(())
    }

    pub(super) fn wake_mail(&self) {
        self.mail.wake.notify_one();
    }

    pub(super) fn mail_own_away(self: &Arc<Self>) {
        let Some(list) = self.own_list() else { return };
        for entry in list.devices().iter().filter(|e| e.device.endpoint != self.id() && !self.connected(&e.device.endpoint)) {
            self.mail_soon(entry.device.endpoint);
        }
    }

    fn own_state_for(&self, endpoint: &EndpointId) -> Option<([u8; 32], Vec<Item>)> {
        if self.shared.owner(endpoint) != self.person() {
            return None;
        }
        let (digest, items) = self.shared.carried_items();
        let mailed = self.mail.own_mailed.lock().expect("own mailed").get(endpoint) == Some(&digest);
        (!mailed && !items.is_empty()).then_some((digest, items))
    }

    pub(super) fn mail_soon(self: &Arc<Self>, endpoint: EndpointId) {
        if self.shared.circle.read().expect("circle").mail.address(&endpoint).is_none() {
            return;
        }
        self.mail.pending.lock().expect("mail pending").insert(endpoint);
        if self.mail.scheduled.swap(true, Ordering::SeqCst) {
            return;
        }
        let node = Arc::downgrade(self);
        tokio::spawn(async move {
            tokio::time::sleep(MAIL_AFTER).await;
            let Some(node) = node.upgrade() else { return };
            node.mail.scheduled.store(false, Ordering::SeqCst);
            node.mail_pending().await;
        });
    }

    async fn mail_pending(&self) {
        let _one = self.mail.sending.lock().await;
        let endpoints = std::mem::take(&mut *self.mail.pending.lock().expect("mail pending"));
        let Some(account) = self.mail.account.lock().expect("mail account").clone() else { return };
        let route = self.settings().proxy;
        let mut smtp = None;
        for endpoint in endpoints {
            let circle = self.circle();
            let Some(entry) = circle.mail.address(&endpoint).cloned() else { continue };
            let mut waiting: Vec<Item> =
                circle.items.waiting_for(&endpoint, now()).into_iter().filter(|item| !circle.mail.mailed(&endpoint, &item.id)).collect();
            let own_state = self.own_state_for(&endpoint);
            waiting.extend(own_state.iter().flat_map(|(_, items)| items.iter().cloned()));
            let owner = self.shared.owner(&endpoint).filter(|owner| circle.friend(owner).is_some());
            let mut all_sent = true;
            for batch in crate::messages::batches_within(waiting, MAX_PAYLOAD / 2).into_iter().flat_map(|b| chunks(b, MAX_ITEMS)) {
                let Some(mail) = crate::mail::compose(&account.address, &entry.address, &entry.key, &batch, now()) else { continue };
                if !self.mail.budget.lock().expect("mail budget").send(mail.len() as u64, now()) {
                    all_sent = false;
                    break;
                }
                if smtp.is_none() {
                    match crate::mail::smtp(&route, &account).await {
                        Ok(opened) => smtp = Some(opened),
                        Err(error) => {
                            tracing::debug!(target: "burrow", %error, "email: could not reach the outgoing server");
                            return;
                        }
                    }
                }
                let sent = smtp.as_mut().expect("an smtp session").send(&account.address, &entry.address, mail).await;
                if let Err(error) = sent {
                    tracing::debug!(target: "burrow", %error, "email: the outgoing server did not take a mail");
                    (smtp, all_sent) = (None, false);
                    continue;
                }
                let ids: Vec<[u8; 16]> = batch.iter().map(|item| item.id).collect();
                self.shared.change(|circle| {
                    let items = &circle.items;
                    circle.mail.mark(endpoint, ids.iter().copied(), |device, id| items.holds(device, id));
                });
                self.mail.status.send_modify(|status| status.sent = Some(now()));
                if let Some(owner) = owner
                    && self.shared.held_for(ids.iter().map(|id| (*id, owner)))
                {
                    self.shared.tell_reached();
                }
            }
            if let (true, Some((digest, _))) = (all_sent, own_state) {
                self.mail.own_mailed.lock().expect("own mailed").insert(endpoint, digest);
            }
        }
        if let Some(smtp) = smtp {
            smtp.quit().await;
        }
    }

    async fn tell_mail(&self, address: Option<&str>) {
        let me = self.id();
        if self.shared.change_if(|circle| circle.mail.tell_own(me, address, now())) {
            self.shared.tell_mail_entries(|_| true).await;
        }
    }

    pub(super) async fn probe_mail(&self) -> Vec<crate::Probe> {
        let Some(account) = self.mail.account.lock().expect("mail account").clone() else { return Vec::new() };
        let route = self.settings().proxy;
        let probe = |target: String, started: std::time::Instant, outcome: Result<(), Failure>| crate::Probe {
            target,
            reached: outcome.is_ok(),
            ms: started.elapsed().as_millis() as u64,
            note: outcome.err().map_or_else(|| account.address.clone(), |e| e.to_string()),
        };
        let late = || Failure::Network("no answer within 8 s".into());
        let started = std::time::Instant::now();
        let imap = tokio::time::timeout(PROBE, async {
            let mut session = crate::mail::imap(&route, &account).await?;
            let _ = session.logout().await;
            Ok(())
        });
        let imap = probe(format!("imap {}", account.imap.host), started, imap.await.unwrap_or_else(|_| Err(late())));
        let started = std::time::Instant::now();
        let smtp = tokio::time::timeout(PROBE, async {
            crate::mail::smtp(&route, &account).await?.quit().await;
            Ok(())
        });
        vec![imap, probe(format!("smtp {}", account.smtp.host), started, smtp.await.unwrap_or_else(|_| Err(late())))]
    }
}

impl Shared {
    pub(super) async fn tell_mail_entries(&self, to: impl Fn(&Peer) -> bool) {
        for session in self.members_where(to) {
            let entries = self.mail_entries_for(session.peer());
            if !entries.is_empty() {
                let _ = write(&session, &Wire::Mail(entries)).await;
            }
        }
    }

    fn devices_of_circle(circle: &Circle) -> impl Iterator<Item = EndpointId> + '_ {
        circle.friends().flat_map(|(_, f)| f.list.devices().iter().map(|e| e.device.endpoint))
    }

    pub(super) fn mail_entries_for(&self, peer: &Peer) -> Vec<MailEntry> {
        let own_peer = self.own_device(peer);
        if !own_peer && !self.member(peer) {
            return Vec::new();
        }
        let ours: BTreeSet<EndpointId> = self.local().list.iter().flat_map(|l| l.devices().iter().map(|e| e.device.endpoint)).collect();
        let circle = self.circle.read().expect("circle");
        if own_peer {
            let friends: BTreeSet<EndpointId> = Self::devices_of_circle(&circle).collect();
            circle.mail.entries(|device| ours.contains(device) || friends.contains(device))
        } else {
            circle.mail.entries(|device| ours.contains(device))
        }
    }

    pub(super) fn take_mail_entries(&self, peer: &Peer, person: PersonId, entries: Vec<MailEntry>) {
        let local = self.local();
        let me = local.device.endpoint();
        let allowed: BTreeSet<EndpointId> = if self.own_device(peer) {
            let ours = local.list.iter().flat_map(|l| l.devices().iter().map(|e| e.device.endpoint));
            let circle = self.circle.read().expect("circle");
            ours.chain(Self::devices_of_circle(&circle)).collect()
        } else if self.member(peer) {
            let circle = self.circle.read().expect("circle");
            circle.friend(&person).map(|f| f.list.devices().iter().map(|e| e.device.endpoint).collect()).unwrap_or_default()
        } else {
            BTreeSet::new()
        };
        if !allowed.is_empty() {
            self.change_if(|circle| circle.mail.learn(entries, |device| *device != me && allowed.contains(device), now()));
        }
    }
}

fn uid_set(uids: &[u32]) -> String {
    uids.iter().map(u32::to_string).collect::<Vec<_>>().join(",")
}

fn chunks(items: Vec<Item>, size: usize) -> Vec<Vec<Item>> {
    let mut items = items.into_iter().peekable();
    let mut out = Vec::new();
    while items.peek().is_some() {
        out.push(items.by_ref().take(size).collect());
    }
    out
}

async fn mail_loop(node: Weak<Node>) {
    let mut backoff = BACKOFF;
    loop {
        let Some(alive) = node.upgrade() else { return };
        match alive.mail_round().await {
            Ended::Off => {
                alive.mail_note(MailState::Off, "");
                return;
            }
            Ended::Failed { note, was_ready } => {
                tracing::debug!(target: "burrow", %note, "email path paused");
                alive.mail_note(MailState::Failing, note);
                if was_ready {
                    backoff = BACKOFF;
                }
            }
        }
        drop(alive);
        tokio::time::sleep(backoff).await;
        backoff = (backoff * 2).min(MAX_BACKOFF);
    }
}
