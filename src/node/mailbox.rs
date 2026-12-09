use super::*;
use crate::{
    Item, MailboxLimits,
    mailbox::{
        AHEAD, Ask, DAY, Host, Offer, Used, Volunteer, mailbox_link, offer, owner, read_link, sign_fetch, sign_register, token, token_hash,
        token_key,
    },
};

const LINK_WAIT: Duration = Duration::from_secs(60);
const LOOK_BACK: u64 = 14;

fn friends_hash(friends: &[PersonId]) -> u64 {
    let bytes: Vec<u8> = friends.iter().flat_map(PersonId::to_bytes).collect();
    u64::from_be_bytes(blake3::hash(&bytes).as_bytes()[..8].try_into().expect("eight bytes"))
}

impl Node {
    pub async fn volunteer_mailbox(&self, limits: MailboxLimits) -> Result<String, Error> {
        if limits.max_item_bytes == 0 || limits.per_sender_bytes == 0 || limits.total_bytes == 0 || limits.keep_days == 0 {
            return Err(Error::Refused("a mailbox needs room for at least one item for a day".into()));
        }
        let secret = self.circle().mailboxes.volunteer.map_or_else(crate::suite::random::<32>, |v| v.secret);
        let volunteer = Volunteer { secret, limits };
        self.stop_hosting().await;
        let host = Host::start(&self.settings(), &volunteer, self.settings().data.map(|d| d.join("mailbox.bin"))).await?;
        let relay = host.relay(LINK_WAIT).await;
        let id = host.id();
        *self.mailbox_host.lock().await = Some(host);
        self.shared.change(|circle| circle.mailboxes.volunteer = Some(volunteer));
        let relay = relay.ok_or_else(|| Error::Network("no relay answered; a mailbox needs one".into()))?;
        Ok(mailbox_link(id, &relay))
    }

    pub async fn volunteer_link(&self) -> Option<String> {
        let host = self.mailbox_host.lock().await;
        let host = host.as_ref()?;
        Some(mailbox_link(host.id(), &host.relay(Duration::from_secs(5)).await?))
    }

    pub fn volunteering(&self) -> Option<MailboxLimits> {
        self.circle().mailboxes.volunteer.map(|v| v.limits)
    }

    pub async fn stop_volunteering(&self) {
        self.stop_hosting().await;
        self.shared.change(|circle| circle.mailboxes.volunteer = None);
    }

    pub(super) async fn stop_hosting(&self) {
        if let Some(host) = self.mailbox_host.lock().await.take() {
            host.close().await;
        }
    }

    pub(super) async fn resume_hosting(&self) {
        let Some(volunteer) = self.circle().mailboxes.volunteer else { return };
        if let Ok(host) = Host::start(&self.settings(), &volunteer, self.settings().data.map(|d| d.join("mailbox.bin"))).await {
            *self.mailbox_host.lock().await = Some(host);
        }
    }

    pub async fn add_mailbox(self: &Arc<Self>, link: &str) -> Result<(), Error> {
        let addr = read_link(link)?;
        let link = mailbox_link(addr.id, addr.relay_urls().next().expect("a link names its relay"));
        if self.circle().mailboxes.used.iter().any(|u| u.link == link) {
            return Ok(());
        }
        let used = Used { link, seed: crate::suite::random::<32>(), registered: 0, friends: 0, fetched: now() / DAY };
        self.shared.change(|circle| circle.mailboxes.used.push(used));
        self.tend_mailboxes().await;
        self.offer_all().await;
        Ok(())
    }

    pub async fn remove_mailbox(&self, link: &str) -> Result<(), Error> {
        let mut found = false;
        self.shared.change(|circle| {
            let before = circle.mailboxes.used.len();
            circle.mailboxes.used.retain(|u| u.link != link.trim());
            found = circle.mailboxes.used.len() != before;
        });
        if !found {
            return Err(Error::Refused("not one of this device's mailboxes".into()));
        }
        self.offer_all().await;
        Ok(())
    }

    pub fn mailboxes(&self) -> Vec<String> {
        self.circle().mailboxes.used.iter().map(|u| u.link.clone()).collect()
    }

    pub(super) fn offers_for(&self, friend: &PersonId) -> Vec<Offer> {
        let today = now() / DAY;
        self.circle().mailboxes.used.iter().map(|used| offer(used, friend, today)).collect()
    }

    async fn offer_all(&self) {
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for friend in friends {
            if let Some(session) = self.live(&friend) {
                let _ = write(&session, &Wire::Mailboxes(self.offers_for(&friend))).await;
            }
        }
    }

    pub(super) async fn tend_mailboxes(self: &Arc<Self>) {
        let (today, settings) = (now() / DAY, self.settings());
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        let hash = friends_hash(&friends);
        for used in self.circle().mailboxes.used.clone() {
            let Ok(addr) = read_link(&used.link) else { continue };
            if used.registered < today + AHEAD || used.friends != hash {
                let registrations = (today..=today + AHEAD)
                    .map(|day| {
                        let tokens = friends.iter().map(|f| token_hash(&token(&token_key(&used.seed, f), day))).collect();
                        sign_register(&owner(&used.seed, day), tokens, (day + 1) * DAY)
                    })
                    .collect();
                if crate::mailbox::register(&settings, &addr, &Ask::Register(registrations)).await.is_ok() {
                    self.shared.change(|circle| {
                        if let Some(u) = circle.mailboxes.used.iter_mut().find(|u| u.link == used.link) {
                            (u.registered, u.friends) = (today + AHEAD, hash);
                        }
                    });
                }
            }
            let from = used.fetched.max(today.saturating_sub(LOOK_BACK)).min(today);
            let proofs = (from..=today).map(|day| sign_fetch(&owner(&used.seed, day), now())).collect();
            let Ok(items) = crate::mailbox::fetch(&settings, &addr, &Ask::Fetch(proofs)).await else { continue };
            self.shared.change(|circle| {
                if let Some(u) = circle.mailboxes.used.iter_mut().find(|u| u.link == used.link) {
                    u.fetched = today;
                }
            });
            self.take_carried(items.iter().filter_map(|bytes| crate::strict::<Item>(bytes)).collect()).await;
        }
    }

    pub(super) async fn take_carried(&self, items: Vec<Item>) {
        let Some(list) = self.own_list() else { return };
        let me = Peer {
            device: self.shared.local().device.public(),
            list: Some(list),
            capabilities: crate::session::capabilities(),
            purpose: crate::session::Purpose::Friends,
            suite: crate::suite::SUITE_1,
            invited: false,
        };
        for item in items {
            if let Some(message) = self.shared.receive_item(&item, None) {
                let _ = self.sender.send((me.clone(), message)).await;
            }
        }
    }

    pub(super) async fn deposit_for(&self, to: PersonId, items: &[Item]) {
        let offers = self.circle().mailboxes.offered.get(&to).cloned().unwrap_or_default();
        if offers.is_empty() {
            return;
        }
        let (today, settings) = (now() / DAY, self.settings());
        for offer in offers {
            let (Ok(addr), Some((_, mailbox))) = (read_link(&offer.link), offer.boxes.iter().find(|(day, _)| *day == today)) else {
                continue;
            };
            for item in items {
                let key = (item.id, offer.link.clone());
                if self.deposited.lock().expect("deposited").contains(&key) {
                    continue;
                }
                let bytes = postcard::to_stdvec(item).expect("an item encodes");
                if crate::mailbox::deposit(&settings, &addr, *mailbox, token(&offer.token_key, today), &bytes).await.is_ok() {
                    self.deposited.lock().expect("deposited").insert(key);
                    if self.shared.held_for([(item.id, to)]) {
                        self.shared.tell_reached();
                    }
                }
            }
        }
    }
}
