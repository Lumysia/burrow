use super::*;

impl Shared {
    pub(super) fn own_standing(&self, peer: &Peer, list: &DeviceList) -> Option<Option<bool>> {
        let local = self.local.read().expect("local");
        let ours = local.list.as_ref().filter(|ours| ours.person() == list.person())?;
        let named = |l: &DeviceList| l.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device);
        Some(match list.version().cmp(&ours.version()) {
            std::cmp::Ordering::Less if named(ours) => Some(true),
            std::cmp::Ordering::Less => named(list).then_some(false),
            std::cmp::Ordering::Equal => (list == ours && named(ours)).then_some(true),
            std::cmp::Ordering::Greater => named(list).then_some(list.follows(ours, now())),
        })
    }

    pub(super) fn own_behind(&self, peer: &Peer) -> Option<u64> {
        let presented = peer.list.as_ref()?;
        let ours = self.local.read().expect("local").list.clone()?;
        (presented.person() == ours.person() && presented.version() > ours.version()).then_some(ours.version())
    }

    pub(super) fn follow_own_rollover(&self, rollover: (crate::Rollover, DeviceList)) {
        let Some(node) = self.node.get().and_then(std::sync::Weak::upgrade) else { return };
        let mut queue = self.own_rollovers.lock().expect("own rollovers");
        queue.push(rollover);
        if queue.len() > 1 {
            return;
        }
        drop(queue);
        tokio::spawn(async move {
            loop {
                let next = node.shared.own_rollovers.lock().expect("own rollovers").first().cloned();
                let Some((statement, list)) = next else { return };
                let current = node.own_list();
                if let Some(from) = current.filter(|l| l.person() == statement.from()) {
                    let how = super::Install::Followed { from: Box::new(from), statement: Box::new(statement) };
                    let _ = node.install_list(list, how).await;
                }
                let mut queue = node.shared.own_rollovers.lock().expect("own rollovers");
                queue.remove(0);
                if queue.is_empty() {
                    return;
                }
            }
        });
    }

    pub(super) fn follow_own(&self, presented: &DeviceList, lists: Vec<DeviceList>) {
        let (ours, me) = {
            let local = self.local.read().expect("local");
            let Some(ours) = local.list.clone() else { return };
            (ours, local.device.public())
        };
        if presented.person() != ours.person() || presented.version() <= ours.version() {
            return;
        }
        let mut between: Vec<DeviceList> = lists
            .into_iter()
            .filter(|l| l.person() == ours.person() && l.version() > ours.version() && l.version() < presented.version())
            .collect();
        between.sort_by_key(DeviceList::version);
        between.dedup_by_key(|l| l.version());
        if !presented.follows_through(&ours, &between, now()) || presented.find(&me.endpoint).is_some_and(|e| e.device != me) {
            return;
        }
        if let Some(node) = self.node.get().and_then(std::sync::Weak::upgrade) {
            let presented = presented.clone();
            tokio::spawn(async move { node.install_list(presented, super::Install::Follow(between)).await });
        }
    }
}

impl Node {
    pub(super) fn reach_own(self: &Arc<Self>) {
        let Some(list) = self.own_list() else { return };
        let mine = self.id();
        for entry in list.devices().iter().filter(|e| e.device.endpoint != mine) {
            let (node, endpoint) = (self.clone(), entry.device.endpoint);
            tokio::spawn(async move {
                let _ = node.link(endpoint.into(), None).await;
            });
        }
    }
}

impl Shared {
    pub(super) fn share_bonds(&self) {
        let revision = self.circle.read().expect("circle").revision();
        if self.shared_revision.swap(revision, std::sync::atomic::Ordering::Relaxed) == revision {
            return;
        }
        let (Some(node), Ok(runtime)) = (self.node.get().and_then(std::sync::Weak::upgrade), tokio::runtime::Handle::try_current()) else {
            return;
        };
        runtime.spawn(async move {
            for session in node.live_own() {
                send_bonds(&session, &node.shared).await;
            }
            node.carry_to_friends();
            node.mail_own_away();
        });
    }
}

pub(super) async fn send_bonds(session: &Session, shared: &Shared) {
    let (parts, names, colors) = {
        let circle = shared.circle.read().expect("circle");
        (circle.bonds_in_parts(), circle.names(), circle.colors())
    };
    for part in parts {
        if write(session, &Wire::Bonds(Box::new(part))).await.is_err() {
            return;
        }
    }
    if !names.is_empty() && write(session, &Wire::Names(names)).await.is_err() {
        return;
    }
    if !colors.is_empty() {
        let _ = write(session, &Wire::Colors(colors)).await;
    }
}

pub(super) async fn answer_bonds(session: &Session, shared: &Shared, wanted: &[PersonId]) {
    let entries = shared.circle.read().expect("circle").bonded(wanted);
    for batch in crate::messages::batches(entries) {
        if write(session, &Wire::Bonded(batch)).await.is_err() {
            return;
        }
    }
}

pub(super) async fn tell_removed(session: Arc<Session>, shared: Arc<Shared>) {
    let after = session.peer().list.as_ref().map_or(0, DeviceList::version);
    for batch in crate::messages::batches(shared.lists_after(after)) {
        if write(&session, &Wire::Lists(batch)).await.is_err() {
            break;
        }
    }
    let _ = tokio::time::timeout(std::time::Duration::from_secs(10), session.connection().closed()).await;
    session.close(super::REVOKED, b"no longer a current device of this circle");
}
