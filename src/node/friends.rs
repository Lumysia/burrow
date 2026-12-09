use super::*;

impl Node {
    pub fn invite(&self) -> Option<Invite> {
        let person = self.person()?;
        let ticket = self.shared.change(|circle| circle.ticket(now()));
        Some(Invite { person, device: self.id(), ticket })
    }

    pub async fn request(&self, invite: &Invite, name: String) -> Result<(), Error> {
        self.usable()?;
        if self.circle().friend(&invite.person).is_some() {
            return Err(Error::Refused("you are already friends".into()));
        }
        if self.person() == Some(invite.person) {
            return Err(Error::Refused("that is your own invite".into()));
        }
        if self.circle().is_joining() {
            return Err(Error::Stream("this device has not met another of its own yet".into()));
        }
        let session = match self.knock(invite, invite.device).await {
            Ok(session) => Ok(session),
            Err(error) => self.through_door(invite).await.ok_or(error),
        };
        let session = session.map_err(|error| match error {
            Error::Refused(_) => Error::Refused("this invite is used up, expired or revoked; ask for a new one".into()),
            error => error,
        })?;
        let half = self.shared.circle.read().expect("circle").half();
        let reply = self.shared.change(|circle| circle.asking(invite.person, half, name.clone(), None, now()));
        let recovery = self.shared.circle.read().expect("circle").recovery_key();
        write(&session, &Wire::Request { name, ticket: invite.ticket, half, recovery, reply }).await
    }

    async fn knock(&self, invite: &Invite, device: EndpointId) -> Result<Arc<Session>, Error> {
        self.shared.invitations.lock().expect("invitations").insert(device, invite.ticket);
        let session = match self.link(device.into(), Some(invite.person)).await {
            Ok(session) => Ok(session),
            Err(_) => {
                self.locate(&invite.ticket, &device).await;
                self.link(device.into(), Some(invite.person)).await
            }
        };
        self.shared.invitations.lock().expect("invitations").remove(&device);
        session
    }

    pub(super) async fn check_card(&self, invite: &Invite) -> Result<(), Error> {
        self.knock(invite, invite.device)
            .await
            .map(|_| ())
            .map_err(|_| Error::Network("found that code, but the device that published it did not answer; try again later".into()))
    }

    async fn through_door(&self, invite: &Invite) -> Option<Arc<Session>> {
        let devices = self.records()?.find_door(&invite.ticket).await;
        for device in devices.into_iter().filter(|d| *d != invite.device) {
            if let Ok(session) = self.knock(invite, device).await {
                return Some(session);
            }
        }
        None
    }

    pub async fn accept(&self, person: PersonId, name: String) -> Result<(), Error> {
        self.usable()?;
        let answered = self.shared.change(|circle| circle.answer_ask(&person, now()));
        let crate::circle::Asked { name: their_name, list, half: theirs, recovery: their_recovery, reply, .. } =
            answered.ok_or_else(|| Error::Refused("no open request from them".into()))?;
        let half = self.shared.circle.read().expect("circle").half();
        self.shared.change(|circle| {
            circle.add(their_name, list, half, None, Some(theirs));
            circle.friend_recovery(&person, their_recovery);
            circle.shown_as(&person, name);
            circle.owe_welcome(person, reply);
        });
        self.settle_owed();
        Ok(())
    }

    pub(super) fn settle_owed(&self) {
        if let Some(node) = self.shared.node.get().and_then(std::sync::Weak::upgrade) {
            tokio::spawn(async move { node.say_owed().await });
        }
    }

    pub(super) async fn say_owed(&self) {
        self.say_farewells().await;
        let welcomes = self.shared.circle.read().expect("circle").welcomes();
        for person in welcomes {
            let Some(wire) = self.shared.welcome(&person) else { continue };
            if self.deliver(&person, &wire).await.is_ok() {
                self.shared.change_if(|circle| circle.welcomed(&person));
                self.shared.tell_presence(|peer| peer.person() == Some(person)).await;
                self.shared.tell_mail_entries(|peer| peer.person() == Some(person)).await;
            }
        }
    }

    pub fn set_own_profile(&self, name: String, picture: Option<(Vec<u8>, crate::Attachment)>) -> Result<(), Error> {
        let (hash, picture) = picture.unzip();
        let look = crate::messages::Look::of(hash);
        if self.shared.change(|circle| circle.set_profile(name, look, picture, now())) {
            Ok(())
        } else {
            Err(Error::Refused("a profile name is at most 256 bytes, and a picture avatar comes with its picture".into()))
        }
    }

    pub fn set_presence(&self, own: crate::Presence, friends: crate::Presence) {
        *self.shared.presence.lock().expect("presence") = Some((own, friends));
        let shared = self.shared.clone();
        tokio::spawn(async move { shared.tell_presence(|_| true).await });
    }

    pub fn name_device(&self, device: EndpointId, name: String) -> Result<(), Error> {
        if name.len() > crate::identity::MAX_LABEL {
            return Err(Error::Refused(format!("a device name is at most {} bytes", crate::identity::MAX_LABEL)));
        }
        let list = self.own_list().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        list.find(&device).ok_or_else(|| Error::Refused("not one of this person's devices".into()))?;
        self.shared.change_if(|circle| circle.name_device(device, name, now()));
        Ok(())
    }

    pub fn color_device(&self, device: EndpointId, color: Option<String>) -> Result<(), Error> {
        if !crate::circle::color_fits(&color) {
            return Err(Error::Refused(format!("a device color is 1 to {} bytes", crate::circle::MAX_COLOR)));
        }
        let list = self.own_list().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        list.find(&device).ok_or_else(|| Error::Refused("not one of this person's devices".into()))?;
        self.shared.change_if(|circle| circle.color_device(device, color, now()));
        Ok(())
    }

    #[cfg(test)]
    pub(crate) fn speak_wire(&self, wire: Option<(u16, u16)>) {
        let mut capabilities = crate::session::capabilities();
        capabilities.remove("wire");
        capabilities.remove("wire-oldest");
        if let Some((wire, oldest)) = wire {
            capabilities.extend([("wire".to_string(), wire), ("wire-oldest".to_string(), oldest)]);
        }
        self.shared.local.write().expect("local").capabilities = capabilities;
    }

    pub fn compat(&self, devices: impl IntoIterator<Item = EndpointId>) -> Option<crate::session::Compat> {
        let known = self.shared.compat.lock().expect("compat");
        let all: Vec<crate::session::Compat> = devices.into_iter().filter_map(|device| known.get(&device).copied()).collect();
        all.iter().copied().find(|c| *c == crate::session::Compat::Compatible).or_else(|| all.first().copied())
    }

    pub fn device_color(&self, device: &EndpointId) -> Option<String> {
        self.shared.circle.read().expect("circle").device_color(device).map(str::to_owned)
    }

    pub fn device_name(&self, device: &EndpointId) -> Option<String> {
        let named = self.shared.circle.read().expect("circle").device_name(device).map(str::to_owned);
        named.or_else(|| self.own_list()?.find(device).map(|e| e.label.clone()))
    }

    pub fn last_seen(&self, device: &EndpointId) -> Option<u64> {
        if self.connected(device) {
            return Some(now());
        }
        self.shared.seen.lock().expect("seen").get(device).copied()
    }

    pub fn presence(&self) -> Option<crate::Presence> {
        self.shared.presence.lock().expect("presence").clone().map(|(own, _)| own)
    }

    pub fn rename_friend(&self, person: PersonId, name: String) -> Result<(), Error> {
        if name.len() > crate::circle::MAX_NAME {
            return Err(Error::Refused("a name is at most 256 bytes".into()));
        }
        self.circle().friend(&person).ok_or_else(|| Error::Refused("not a friend".into()))?;
        self.shared.change_if(|circle| circle.rename_friend(&person, name, now()));
        Ok(())
    }

    pub fn own_profile(&self) -> Option<crate::OwnProfile> {
        self.shared.circle.read().expect("circle").own_profile().cloned()
    }

    pub async fn decline(&self, person: PersonId) -> Result<(), Error> {
        let answered = self.shared.change(|circle| circle.answer_ask(&person, now()));
        let list = answered.ok_or_else(|| Error::Refused("no open request from them".into()))?.list;
        if let Some(node) = self.shared.node.get().and_then(std::sync::Weak::upgrade) {
            tokio::spawn(async move {
                let _ = node.deliver_to(&list, &Wire::Message(Message::Decline)).await;
            });
        }
        Ok(())
    }

    pub(super) fn fall_back_to_letter(self: &Arc<Self>, person: PersonId, id: [u8; 16], text: &str) {
        let Some(body) = crate::records::fallback_letter(&id, text) else { return };
        let node = Arc::downgrade(self);
        tokio::spawn(async move {
            tokio::time::sleep(LETTER_AFTER).await;
            let Some(node) = node.upgrade() else { return };
            if node.still_waiting(&person, &id) {
                let _ = node.post(person, &body).await;
            }
        });
    }

    fn still_waiting(&self, person: &PersonId, id: &[u8; 16]) -> bool {
        if self.live(person).is_some() {
            return false;
        }
        let circle = self.circle();
        circle.friend(person).is_some_and(|friend| friend.list.devices().iter().any(|e| circle.items.holds(&e.device.endpoint, id)))
    }

    pub(super) async fn withdraw_letters(&self, person: PersonId, ids: &[[u8; 16]]) {
        let mut outbox = None;
        for id in ids {
            let mut withdrawn = None;
            self.shared.change_if(|circle| {
                withdrawn = circle.withdraw_letter(&person, id);
                withdrawn.is_some()
            });
            outbox = withdrawn.or(outbox);
        }
        if let (Some(outbox), Some(records), Some(pair)) = (outbox, self.records(), self.circle().pair(&person)) {
            let _ = records.post(&pair, &self.id(), &outbox).await;
        }
    }

    pub async fn post(&self, person: PersonId, body: &[u8]) -> Result<(), Error> {
        self.usable()?;
        if body.len() > MAX_LETTER {
            return Err(Error::Refused("a letter is too long".into()));
        }
        let outbox = self.shared.change(|circle| circle.queue_letter(&person, body.to_vec(), now()));
        let outbox = outbox.ok_or_else(|| Error::Stream("not a friend".into()))?;
        if let Some(session) = self.live(&person)
            && write(&session, &Wire::Letters(outbox.clone())).await.is_ok()
        {
            return Ok(());
        }
        if let (Some(records), Some(pair)) = (&self.records(), self.circle().pair(&person)) {
            let _ = records.post(&pair, &self.id(), &outbox).await;
        }
        Ok(())
    }

    pub async fn collect(&self) -> Vec<(PersonId, [u8; 16], Letter)> {
        let Some(records) = &self.records() else {
            return Vec::new();
        };
        let circle = self.circle();
        let friends: Vec<(PersonId, [u8; 32], DeviceList)> =
            circle.pairs().filter_map(|(p, pair)| Some((p, pair, circle.friend(&p)?.list.clone()))).collect();
        let mut fresh = Vec::new();
        for (person, pair, list) in friends {
            for device in list.devices().iter().map(|e| e.device.endpoint) {
                let letters = records.letters(&pair, &device).await;
                if !letters.is_empty() {
                    let new = self.shared.surface_letters(&person, device, letters);
                    fresh.extend(new.into_iter().map(|(id, letter)| (person, id, letter)));
                }
            }
            for (device, up_to) in self.circle().ack_due(&person) {
                if let Ok(session) = self.link(device.into(), Some(person)).await
                    && write(&session, &Wire::LettersRead { device, up_to }).await.is_ok()
                {
                    self.shared.change(|circle| circle.acked_by_me(&person, &device, up_to));
                }
            }
        }
        fresh
    }

    pub async fn remove(&self, person: PersonId) -> Result<(), Error> {
        let friend = self.shared.circle.read().expect("circle").friend(&person).cloned();
        friend.ok_or_else(|| Error::Refused("not a friend".into()))?;
        self.shared.change(|circle| {
            circle.remove(&person);
            circle.rotate_finding();
        });
        if let Some(node) = self.shared.node.get().and_then(std::sync::Weak::upgrade) {
            tokio::spawn(async move {
                node.say_farewells().await;
                let friends: Vec<PersonId> = node.circle().friends().map(|(p, _)| *p).collect();
                for person in friends {
                    let _ = node.reach(&person).await;
                }
            });
        }
        Ok(())
    }

    pub(super) async fn say_farewells(&self) {
        let farewells = self.shared.circle.read().expect("circle").farewells();
        for list in farewells {
            if self.deliver_to(&list, &Wire::Message(Message::Remove)).await.is_ok() {
                self.shared.change(|circle| circle.said_farewell(&list.person()));
            }
        }
    }
}
