use subtle::ConstantTimeEq;

use super::*;
use crate::circle::recovery::{ANNOUNCE_FOR, Recovering};

const LOOK_EVERY: Duration = Duration::from_secs(60 * 60);

pub(super) fn rejoin_proof(key: &[u8; 32], session: &Session) -> [u8; 32] {
    crate::suite::derive(session.peer().suite, "rejoin", &[key, &session.binding()])
}

pub fn recovered(old: &Identity, new: &Identity, entry: DeviceEntry) -> crate::Saved {
    let list = new.list(vec![entry]);
    let now = now();
    let mut circle = Circle::new();
    circle.set_own(Some(&list));
    circle.hold_recovery_key(new.id(), new.recovery_key());
    circle.recovering =
        Some(Recovering { key: old.recovery_key(), until: now + ANNOUNCE_FOR, statement: old.roll_over(new), list: list.clone() });
    circle.announce(old.recovery_key(), new.id(), now);
    crate::Saved::new(Some(list), circle)
}

impl Node {
    pub fn hold_recovery_key(&self, identity: &Identity) {
        if self.person() == Some(identity.id()) {
            self.shared.change(|circle| circle.hold_recovery_key(identity.id(), identity.recovery_key()));
        }
    }

    pub fn recovering(&self) -> bool {
        self.circle().recovering_key(now()).is_some()
    }

    pub(super) async fn announce_recoveries(&self) {
        let Some(records) = &self.records else { return };
        let now = now();
        for announce in self.circle().announcements(now) {
            let _ = records.announce_recovery(&announce.key, now / crate::records::PERIOD, &announce.to, &self.addr()).await;
        }
    }

    pub(super) async fn find_recovered(self: &Arc<Self>, person: PersonId) {
        let Some(records) = &self.records else { return };
        let Some(key) = self.circle().friend(&person).and_then(|friend| friend.recovery) else { return };
        {
            let mut looked = self.shared.looked.lock().expect("looked");
            if looked.get(&person).is_some_and(|at| at.elapsed() < LOOK_EVERY) {
                return;
            }
            looked.insert(person, std::time::Instant::now());
        }
        let today = now() / crate::records::PERIOD;
        for day in [today, today.saturating_sub(1)] {
            let Some((to, at)) = records.find_recovery(&key, day).await else { continue };
            if to == person {
                continue;
            }
            self.learn(at.clone());
            let Ok(session) = self.link(at.id.into(), Some(to)).await else { continue };
            let half = self.shared.circle.read().expect("circle").half();
            self.shared.change(|circle| circle.asking(to, half, now()));
            let recovery = self.shared.circle.read().expect("circle").recovery_key();
            let _ = write(&session, &Wire::Rejoin { half, recovery, proof: rejoin_proof(&key, &session) }).await;
            return;
        }
    }
}

pub(super) fn take_rejoin(
    session: &Arc<Session>,
    shared: &Shared,
    peer: &Peer,
    half: Keyed,
    recovery: Option<[u8; 32]>,
    proof: [u8; 32],
) -> Option<Message> {
    let recovering = shared.circle.read().expect("circle").recovering.clone().filter(|r| r.until > now())?;
    if !bool::from(proof.ct_eq(&rejoin_proof(&recovering.key, session))) {
        return None;
    }
    let (person, list) = (peer.person()?, peer.list.clone()?);
    if shared.circle.read().expect("circle").friend(&person).is_some() {
        return None;
    }
    let fresh = shared.change(|circle| circle.asked_by(person, String::new(), list, half, recovery, now()));
    let session = session.clone();
    tokio::spawn(async move { write(&session, &Wire::Rollover(Box::new((recovering.statement, recovering.list)))).await });
    fresh.then_some(Message::Request { name: String::new() })
}
