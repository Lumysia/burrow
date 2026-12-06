use std::collections::BTreeSet;

use p2panda_encryption::data_scheme::{GroupSecretId, SecretBundle, decrypt_data};

use super::entry::{Content, Data, Entry, Payload};
use super::state::Group;
use super::{DataId, DeviceId, KEEP, OpId, Role};

impl Group {
    pub(super) fn open(&self, entry: &Entry) -> Opening {
        let Content::Data(data) = entry.content() else { return Opening::Refused };
        let device = DeviceId::from(entry.device());
        if self.core.feeds.get(&device).copied().unwrap_or(0) < data.after || !entry.body.deps.iter().all(|dep| self.core.has(dep)) {
            return Opening::Wait;
        }
        let Some(key) = self.core.signer(entry) else {
            return if self.core.gone.contains(&device) { Opening::Refused } else { Opening::Wait };
        };
        if entry.verify(&key).is_err() {
            return Opening::Forged;
        }
        if !self.core.role_at(&entry.body.deps, &entry.author()).is_some_and(Role::may_post) || self.cut_off(entry, data) {
            return Opening::Refused;
        }
        let Some(secret) = self.core.secrets.get(&data.secret) else { return Opening::Wait };
        let Ok(plaintext) = decrypt_data(&data.ciphertext, secret, data.nonce) else { return Opening::Refused };
        match crate::strict::<Payload>(&plaintext) {
            Some(payload) => Opening::Opened(payload),
            None => Opening::Refused,
        }
    }

    fn cut_off(&self, entry: &Entry, data: &Data) -> bool {
        let device = DeviceId::from(entry.device());
        let mut from: Vec<OpId> = entry.body.deps.clone();
        if data.after > 0 {
            from.push(OpId { device, seq: data.after });
        }
        self.core
            .cuts
            .iter()
            .filter(|(_, cut)| cut.seat == entry.author() && !cut.covers(&device, data.number))
            .any(|(op, _)| !self.knows(from.clone(), op))
    }

    fn knows(&self, mut stack: Vec<OpId>, target: &OpId) -> bool {
        let Some(floor) = self.core.clock(target) else { return false };
        let mut seen = BTreeSet::new();
        while let Some(op) = stack.pop() {
            if op == *target {
                return true;
            }
            if !seen.insert(op) || self.core.clock(&op).is_none_or(|clock| clock <= floor) {
                continue;
            }
            if let Some(entry) = self.ops.get(&op) {
                stack.extend(entry.body.deps.iter().copied());
            }
            if op.seq > 1 {
                stack.push(OpId { device: op.device, seq: op.seq - 1 });
            }
        }
        false
    }

    pub fn blobs(&self) -> impl Iterator<Item = &[u8; 32]> {
        self.blobs.keys()
    }

    pub(super) fn take_payload(&mut self, id: DataId, sent: u64, payload: &Payload) {
        if let Payload::Message { attachments, .. } | Payload::Post { attachments, .. } = payload {
            for attachment in attachments {
                if let Ok(hash) = <[u8; 32]>::try_from(attachment.hash.as_slice()) {
                    self.blobs.insert(hash, sent);
                }
            }
        }
        if let Payload::Info { name } = payload
            && self.name.as_ref().is_none_or(|(at, known, _)| (*at, *known) < (sent, id))
        {
            self.name = Some((sent, id, name.clone()));
        }
    }

    pub(super) fn store_data(&mut self, entry: Entry) -> bool {
        let Some(id) = entry.data_id() else { return false };
        let feed = self.data_feeds.entry(id.device).or_default();
        if self.data.contains_key(&id) || !feed.take(id.number) {
            return false;
        }
        self.data.insert(id, entry);
        true
    }

    pub(super) fn prune(&mut self, now: u64) {
        let old: Vec<DataId> = self.data.iter().filter(|(_, entry)| entry.sent().saturating_add(KEEP) < now).map(|(id, _)| *id).collect();
        for id in old {
            self.data.remove(&id);
            self.opened.remove(&id);
            self.data_feeds.entry(id.device).or_default().expire(id.number);
        }
        self.blobs.retain(|_, sent| sent.saturating_add(KEEP) >= now);
        let keep = self.sending_secret(now);
        let stale: Vec<GroupSecretId> = self
            .core
            .secrets
            .secrets()
            .filter(|secret| secret.timestamp() + KEEP < now && Some(secret.id()) != keep)
            .map(|secret| secret.id())
            .collect();
        for secret in stale {
            self.core.secrets = SecretBundle::remove(self.core.secrets.clone(), &secret).0;
        }
    }
}

pub(super) enum Opening {
    Wait,
    Forged,
    Refused,
    Opened(Payload),
}
