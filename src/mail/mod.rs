use std::collections::{BTreeMap, BTreeSet, HashMap};

use iroh::EndpointId;
use serde::{Deserialize, Serialize};

mod chatmail;
mod connect;
mod envelope;

pub(crate) use chatmail::create;
pub(crate) use connect::{Failure, Imap, imap, smtp};
pub(crate) use envelope::{compose, open, sender};

pub const MAIL_RELAYS: &[&str] = &["nine.testrun.org", "chat.adminforge.de", "d.gaufr.es", "chtml.ca"];
pub(crate) const MAX_PAYLOAD: usize = 1 << 20;
pub(crate) const MAX_MAIL: u64 = 2 << 20;
pub(crate) const DAY_IN: u64 = 64 << 20;
pub(crate) const DAY_PER_SENDER: u64 = 8 << 20;
pub(crate) const DAY_OUT: u64 = 64 << 20;
pub(crate) const MAX_ITEMS: usize = 256;
pub(crate) const MAX_ENTRIES: usize = 1024;
const MAX_ADDRESS: usize = 254;
const DAY: u64 = 24 * 60 * 60;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum MailSecurity {
    Tls,
    StartTls,
    Plain,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct MailServer {
    pub host: String,
    pub port: u16,
    pub security: MailSecurity,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct MailAccount {
    pub address: String,
    pub login: String,
    pub password: String,
    pub imap: MailServer,
    pub smtp: MailServer,
}

impl std::fmt::Debug for MailAccount {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MailAccount").field("address", &self.address).field("imap", &self.imap).field("smtp", &self.smtp).finish()
    }
}

impl MailAccount {
    pub(crate) fn on_relay(address: String, password: String, relay: &str) -> Self {
        Self {
            login: address.clone(),
            address,
            password,
            imap: MailServer { host: relay.to_owned(), port: 993, security: MailSecurity::Tls },
            smtp: MailServer { host: relay.to_owned(), port: 465, security: MailSecurity::Tls },
        }
    }

    pub(crate) fn checked(self) -> Result<Self, crate::Error> {
        let fits = |s: &MailServer| !s.host.trim().is_empty() && s.port != 0;
        if !valid_address(&self.address) || self.login.is_empty() || !fits(&self.imap) || !fits(&self.smtp) {
            return Err(crate::Error::Refused("an email account needs an address, a login and both servers".into()));
        }
        Ok(Self { address: self.address.to_lowercase(), ..self })
    }

    pub(crate) fn hidden(&self) -> Self {
        Self { password: String::new(), ..self.clone() }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct MailSettings {
    pub on: bool,
    pub relays: Vec<String>,
    pub account: Option<MailAccount>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum MailState {
    Off,
    Starting,
    Ready,
    Failing,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct MailStatus {
    pub state: MailState,
    pub address: Option<String>,
    pub note: String,
    pub received: Option<u64>,
    pub sent: Option<u64>,
}

impl Default for MailStatus {
    fn default() -> Self {
        Self { state: MailState::Off, address: None, note: String::new(), received: None, sent: None }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MailKept {
    pub(crate) settings: Option<MailSettings>,
    pub(crate) created: Option<MailAccount>,
}

impl MailKept {
    pub fn to_bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(self).expect("mail settings encode")
    }

    pub fn from_bytes(bytes: &[u8]) -> Option<Self> {
        crate::strict(bytes)
    }

    pub(crate) fn settings(&self, relays: &[String]) -> MailSettings {
        self.settings.clone().unwrap_or_else(|| MailSettings { on: true, relays: relays.to_vec(), account: None })
    }
}

pub(crate) fn valid_address(address: &str) -> bool {
    let fits = |c: char| c.is_ascii_graphic() && !"<>()[],;:\\\"".contains(c);
    let mut parts = address.split('@');
    let (Some(local), Some(domain), None) = (parts.next(), parts.next(), parts.next()) else { return false };
    address.len() <= MAX_ADDRESS && !local.is_empty() && domain.contains('.') && address.chars().all(fits)
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct MailEntry {
    pub(crate) device: EndpointId,
    pub(crate) address: String,
    pub(crate) key: [u8; 32],
    pub(crate) at: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct MailBook {
    entries: BTreeMap<EndpointId, MailEntry>,
    mailed: BTreeSet<(EndpointId, [u8; 16])>,
}

impl MailBook {
    pub(crate) fn learn(&mut self, entries: Vec<MailEntry>, may: impl Fn(&EndpointId) -> bool, now: u64) -> bool {
        let mut changed = false;
        for entry in entries.into_iter().take(MAX_ENTRIES) {
            let shaped = entry.address.is_empty() || valid_address(&entry.address);
            let newer = self.entries.get(&entry.device).is_none_or(|known| entry.at > known.at);
            if shaped && newer && entry.at <= now.saturating_add(crate::identity::SKEW) && may(&entry.device) {
                self.entries.insert(entry.device, MailEntry { address: entry.address.to_lowercase(), ..entry });
                changed = true;
            }
        }
        changed
    }

    pub(crate) fn address(&self, device: &EndpointId) -> Option<&MailEntry> {
        self.entries.get(device).filter(|e| !e.address.is_empty())
    }

    pub(crate) fn entries(&self, of: impl Fn(&EndpointId) -> bool) -> Vec<MailEntry> {
        self.entries.values().filter(|e| of(&e.device)).take(MAX_ENTRIES).cloned().collect()
    }

    pub(crate) fn device_of(&self, address: &str, of: impl Fn(&EndpointId) -> bool) -> Option<EndpointId> {
        self.entries.values().find(|e| !e.address.is_empty() && e.address == address && of(&e.device)).map(|e| e.device)
    }

    pub(crate) fn tell_own(&mut self, device: EndpointId, address: Option<&str>, now: u64) -> bool {
        let address = address.map(str::to_lowercase).unwrap_or_default();
        let known = self.entries.get(&device);
        if known.map_or(address.is_empty(), |k| k.address == address) {
            return false;
        }
        let at = known.map_or(now, |k| now.max(k.at + 1));
        let key = if address.is_empty() { [0; 32] } else { crate::suite::random::<32>() };
        self.entries.insert(device, MailEntry { device, address, key, at });
        true
    }

    pub(crate) fn mailed(&self, device: &EndpointId, id: &[u8; 16]) -> bool {
        self.mailed.contains(&(*device, *id))
    }

    pub(crate) fn mark(
        &mut self,
        device: EndpointId,
        ids: impl IntoIterator<Item = [u8; 16]>,
        still: impl Fn(&EndpointId, &[u8; 16]) -> bool,
    ) {
        self.mailed.extend(ids.into_iter().map(|id| (device, id)));
        self.mailed.retain(|(d, id)| still(d, id));
    }
}

#[derive(Default)]
pub(crate) struct Budget {
    day: u64,
    taken: u64,
    sent: u64,
    from: HashMap<String, u64>,
}

impl Budget {
    fn today(&mut self, now: u64) {
        if self.day != now / DAY {
            *self = Self { day: now / DAY, ..Self::default() };
        }
    }

    pub(crate) fn take(&mut self, sender: &str, size: u64, now: u64) -> bool {
        self.today(now);
        let from = self.from.get(sender).copied().unwrap_or(0);
        if size > MAX_MAIL || self.taken + size > DAY_IN || from + size > DAY_PER_SENDER {
            return false;
        }
        self.taken += size;
        self.from.insert(sender.to_owned(), from + size);
        true
    }

    pub(crate) fn send(&mut self, size: u64, now: u64) -> bool {
        self.today(now);
        if self.sent + size > DAY_OUT {
            return false;
        }
        self.sent += size;
        true
    }
}

#[cfg(test)]
mod tests;
