use super::*;

impl Node {
    pub async fn set_list(self: &Arc<Self>, list: DeviceList) -> Result<(), Error> {
        self.keeping()?;
        if list.find(&self.id()).is_none() {
            return Err(Error::Refused(
                "this device is the keeper; hand the keeper role to another device before removing this one".into(),
            ));
        }
        self.install_list(list, Install::Change).await
    }

    pub(super) async fn install_list(self: &Arc<Self>, list: DeviceList, how: Install) -> Result<(), Error> {
        list.verify().map_err(|_| Error::Handshake("a list that does not verify".into()))?;
        {
            let mut local = self.shared.local.write().expect("local");
            let mut history = self.shared.history.write().expect("history");
            let mut circle = self.shared.circle.write().expect("circle");
            let current = local.list.clone();
            match (&how, &current) {
                (Install::Change, Some(current)) if current.person() == list.person() && list.follows_through(current, &[], now()) => {}
                (Install::Follow(between), Some(current))
                    if current.person() == list.person() && list.follows_through(current, between, now()) =>
                {
                    history.retain(|l| l.version() <= current.version());
                    history.extend(between.iter().cloned());
                }
                (Install::Moved { lists, from, .. }, Some(current)) if current == from.as_ref() && lists.last() == Some(&list) => {
                    history.clear()
                }
                (Install::Followed { from, statement }, Some(current))
                    if current == from.as_ref()
                        && statement.follows(current, now()).is_ok()
                        && list.person() == statement.to()
                        && list.key() == statement.new_key() =>
                {
                    history.clear()
                }
                (Install::Adopted(lists), None) if lists.last() == Some(&list) => *history = lists[..lists.len() - 1].to_vec(),
                (Install::Change | Install::Follow(_), _) => {
                    return Err(Error::Handshake("a list that does not follow this device's newest".into()));
                }
                _ => return Err(Error::Handshake("not a list this device may take".into())),
            }
            history.retain(|l| l.version() < list.version() || l.person() != list.person());
            history.push(list.clone());
            let extra = history.len().saturating_sub(HISTORY);
            history.drain(..extra);
            let dropped = current
                .is_some_and(|old| old.person() == list.person() && old.devices().iter().any(|e| list.find(&e.device.endpoint).is_none()));
            circle.set_own(Some(&list));
            match how {
                Install::Change if dropped => circle.rekey(),
                Install::Moved { statement, .. } => {
                    circle.fresh_keys();
                    circle.start_rollover(*statement, list.clone());
                }
                Install::Followed { statement, .. } => {
                    circle.forget_halves();
                    circle.start_rollover(*statement, list.clone());
                }
                _ => {}
            }
            local.list = Some(list);
        }
        self.shared.changed();
        let mut superseded: Vec<Arc<Session>> = self.links.lock().await.drain().map(|(_, session)| session).collect();
        superseded.extend(self.shared.sessions.lock().expect("sessions").drain().filter_map(|(_, live)| live.session.upgrade()));
        tokio::spawn(async move {
            tokio::time::sleep(SUPERSEDED_GRACE).await;
            for session in superseded {
                session.close(0, b"the device list changed");
            }
        });
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for person in friends {
            let node = self.clone();
            tokio::spawn(async move {
                let _ = node.reach(&person).await;
            });
        }
        self.reach_own();
        Ok(())
    }

    pub async fn roll_over(self: &Arc<Self>, from: &Identity, to: &Identity, devices: Vec<DeviceEntry>) -> Result<DeviceList, Error> {
        self.keeping()?;
        let old = self.own_list().ok_or_else(|| Error::Handshake("no device list".into()))?;
        if old.key() != &from.public() {
            return Err(Error::Handshake("not this person's identity".into()));
        }
        let list = to.list_kept_by(self.id(), devices);
        let statement = from.roll_over(to);
        let digest = recovery::rollover_digest(&statement, &list);
        self.move_to(statement, list.clone(), old).await?;
        self.shared.change(|circle| {
            circle.announce(from.recovery_secret(), to.id(), digest, now());
            circle.hold_recovery_key(to.id(), to.recovery_key());
        });
        self.announce_recoveries().await;
        Ok(list)
    }

    pub(crate) async fn move_to(self: &Arc<Self>, statement: crate::Rollover, list: DeviceList, from: DeviceList) -> Result<(), Error> {
        statement.follows(&from, now()).map_err(|_| Error::Handshake("not this person's rollover".into()))?;
        if list.person() != statement.to() || list.key() != statement.new_key() {
            return Err(Error::Handshake("a list of another person".into()));
        }
        self.install_list(list.clone(), Install::Moved { lists: vec![list], from: Box::new(from), statement: Box::new(statement) })
            .await
            .map_err(|_| Error::Handshake("the device list changed meanwhile; link again".into()))
    }

    pub fn history(&self) -> Vec<DeviceList> {
        self.shared.history.read().expect("history").clone()
    }

    pub(crate) async fn adopt_lists(self: &Arc<Self>, list: DeviceList, lists: Vec<DeviceList>) -> Result<(), Error> {
        self.install_list(list, Install::Adopted(lists)).await
    }
}
