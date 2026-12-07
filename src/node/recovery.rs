use subtle::ConstantTimeEq;

use super::*;
use crate::circle::recovery::{ANNOUNCE_FOR, Recovering};
use crate::{RecoveryKey, Rollover};

const LOOK_EVERY: Duration = Duration::from_secs(5 * 60);
const ANSWER_TIME: Duration = Duration::from_secs(20);
const MAX_CHAIN: usize = 4;

pub(crate) fn rollover_digest(statement: &Rollover, list: &DeviceList) -> [u8; 32] {
    let encoded = postcard::to_stdvec(&(statement, list)).expect("a rollover encodes");
    crate::suite::derive(crate::suite::SUITE_1, "recovery rollover", &[&encoded])
}

pub(super) fn rejoin_proof(key: &RecoveryKey, session: &Session) -> [u8; 32] {
    crate::suite::derive(session.peer().suite, "rejoin", &[&key.signer, &key.seal, &session.binding()])
}

pub fn recovered(old: &Identity, new: &Identity, entry: DeviceEntry) -> crate::Saved {
    let list = new.list(vec![entry]);
    let statement = old.roll_over(new);
    let rollover = rollover_digest(&statement, &list);
    let now = now();
    let mut circle = Circle::new();
    circle.set_own(Some(&list));
    circle.hold_recovery_key(new.id(), new.recovery_key());
    circle.recovering = Some(Recovering { secret: old.recovery_secret(), until: now + ANNOUNCE_FOR, statement, list: list.clone() });
    circle.announce(old.recovery_secret(), new.id(), rollover, now);
    crate::Saved::new(Some(list), circle)
}

fn chain_follows(known: &DeviceList, chain: &[(Rollover, DeviceList)], to: PersonId, digest: &[u8; 32], now: u64) -> bool {
    let mut from = known.clone();
    for (statement, list) in chain {
        let fits = statement.from() == from.person() && list.person() == statement.to() && list.key() == statement.new_key();
        if !fits || statement.follows(&from, now).is_err() || list.verify().is_err() {
            return false;
        }
        from = list.clone();
    }
    chain.last().is_some_and(|(statement, list)| list.person() == to && rollover_digest(statement, list) == *digest)
}

impl Node {
    pub fn hold_recovery_key(&self, identity: &Identity) {
        if self.person() == Some(identity.id()) {
            self.shared.change(|circle| circle.hold_recovery_key(identity.id(), identity.recovery_key()));
        }
    }

    pub fn recovering(&self) -> bool {
        self.circle().recovering_now(now())
    }

    pub(super) async fn announce_recoveries(&self) {
        let Some(records) = &self.records() else { return };
        let now = now();
        for announce in self.circle().announcements(now) {
            let day = now / crate::records::PERIOD;
            let _ = records.announce_recovery(&announce.secret, day, &announce.to, &announce.rollover, &self.addr()).await;
        }
    }

    pub(super) async fn find_recovered(self: &Arc<Self>, person: PersonId) {
        let Some(records) = &self.records() else { return };
        let Some(friend) = self.circle().friend(&person).cloned() else { return };
        let Some(key) = friend.recovery else { return };
        {
            let mut looked = self.shared.looked.lock().expect("looked");
            if looked.get(&person).is_some_and(|at| at.elapsed() < LOOK_EVERY) {
                return;
            }
            looked.insert(person, std::time::Instant::now());
        }
        let today = now() / crate::records::PERIOD;
        for day in [today, today.saturating_sub(1)] {
            let Some((to, digest, at)) = records.find_recovery(&key, day).await else { continue };
            if to == person {
                continue;
            }
            self.learn(at.clone());
            let Some(chain) = self.ask_chain(at.clone(), to).await else { continue };
            if !chain_follows(&friend.list, &chain, to, &digest, now()) {
                continue;
            }
            for (statement, list) in chain {
                let _ = self.shared.change(|circle| circle.roll_over(&statement, &list, now()));
            }
            if self.circle().moved_to(&person) == Some(to) {
                self.rejoin(person, to, &key, at).await;
                return;
            }
        }
    }

    async fn ask_chain(&self, at: EndpointAddr, to: PersonId) -> Option<Vec<(Rollover, DeviceList)>> {
        let session = self.dial(at, Purpose::Recover).await.ok()?;
        if session.peer().person() != Some(to) {
            session.close(0, b"not who was asked for");
            return None;
        }
        let mut chain = Vec::new();
        let read = async {
            while chain.len() < MAX_CHAIN {
                let Ok(mut stream) = session.accept_uni().await else { break };
                let Ok(bytes) = stream.read_all(crate::messages::MAX_MESSAGE).await else { break };
                match Wire::decode(&bytes) {
                    Some(Wire::Rollover(link)) => chain.push(*link),
                    _ => break,
                }
            }
        };
        let _ = tokio::time::timeout(ANSWER_TIME, read).await;
        session.close(0, b"done");
        (!chain.is_empty()).then_some(chain)
    }

    async fn rejoin(self: &Arc<Self>, old: PersonId, to: PersonId, key: &RecoveryKey, at: EndpointAddr) {
        if self.reach(&to).await.is_ok() && self.circle().pair(&to).is_some() {
            return;
        }
        let Ok(session) = self.link(at, Some(to)).await else { return };
        let (half, name) = {
            let circle = self.shared.circle.read().expect("circle");
            (circle.half(), circle.friend(&to).map(|f| f.shown_as.clone()).unwrap_or_default())
        };
        let reply = self.shared.change(|circle| circle.asking(to, half, name.clone(), Some(old), now()));
        let recovery = self.shared.circle.read().expect("circle").recovery_key();
        let _ = write(&session, &Wire::Rejoin { name, half, recovery, proof: rejoin_proof(key, &session), reply }).await;
    }
}

pub(super) async fn answer(session: Session, shared: Arc<Shared>) {
    let chain = {
        let circle = shared.circle.read().expect("circle");
        match circle.recovering.as_ref().filter(|r| r.until > now()) {
            Some(recovering) => vec![(recovering.statement.clone(), recovering.list.clone())],
            None => circle.own_rollovers(),
        }
    };
    for link in chain {
        if write(&session, &Wire::Rollover(Box::new(link))).await.is_err() {
            return;
        }
    }
    let _ = tokio::time::timeout(ANSWER_TIME, session.connection().closed()).await;
}

pub(super) fn answers_recovery(shared: &Shared, peer: &Peer) -> bool {
    let circle = shared.circle.read().expect("circle");
    peer.list.is_none() && (circle.recovering_now(now()) || !circle.announcements(now()).is_empty())
}

pub(super) fn take_rejoin(
    session: &Arc<Session>,
    shared: &Shared,
    peer: &Peer,
    rejoin: (String, Keyed, Option<RecoveryKey>, [u8; 32], [u8; 32]),
) -> Option<Message> {
    let (name, half, recovery, proof, reply) = rejoin;
    let recovering = shared.circle.read().expect("circle").recovering.clone().filter(|r| r.until > now())?;
    if !bool::from(proof.ct_eq(&rejoin_proof(&recovering.secret.public(), session))) {
        return None;
    }
    let (person, list) = (peer.person()?, peer.list.clone()?);
    if shared.circle.read().expect("circle").friend(&person).is_some() {
        return None;
    }
    let fresh = shared.change(|circle| {
        circle.asked_by(person, crate::circle::Asked { name: name.clone(), list, half, recovery, reply, ticket: None }, now())
    });
    fresh.then_some(Message::Request { name })
}
