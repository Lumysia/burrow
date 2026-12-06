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
        self.shared.invitations.lock().expect("invitations").insert(invite.device, invite.ticket);
        let session = match self.link(invite.device.into(), Some(invite.person)).await {
            Ok(session) => Ok(session),
            Err(_) => {
                self.locate(&invite.ticket, &invite.device).await;
                self.link(invite.device.into(), Some(invite.person)).await
            }
        };
        self.shared.invitations.lock().expect("invitations").remove(&invite.device);
        let session = session?;
        let half = self.shared.circle.read().expect("circle").half();
        self.shared.change(|circle| circle.asking(invite.person, half, name.clone(), None, now()));
        let recovery = self.shared.circle.read().expect("circle").recovery_key();
        write(&session, &Wire::Request { name, ticket: invite.ticket, half, recovery }).await
    }

    pub async fn accept(&self, person: PersonId, name: String) -> Result<(), Error> {
        self.usable()?;
        let answered = self.shared.change(|circle| circle.answer_ask(&person, now()));
        let (their_name, list, theirs, their_recovery) = answered.ok_or_else(|| Error::Refused("no open request from them".into()))?;
        let half = self.shared.circle.read().expect("circle").half();
        let (finding, recovery) = self.shared.change(|circle| {
            circle.add(their_name, list, half, None, Some(theirs));
            circle.friend_recovery(&person, their_recovery);
            circle.shown_as(&person, name.clone());
            (*circle.finding(), circle.recovery_key())
        });
        self.deliver(&person, &Wire::Accept { name, finding, half, recovery }).await
    }

    pub fn set_own_profile(&self, name: String, avatar: crate::Avatar, picture: Option<crate::Attachment>) -> Result<(), Error> {
        if self.shared.change(|circle| circle.set_profile(name, avatar, picture, now())) {
            Ok(())
        } else {
            Err(Error::Refused("a profile name is at most 256 bytes, and a picture avatar comes with its picture".into()))
        }
    }

    pub fn own_profile(&self) -> Option<crate::OwnProfile> {
        self.shared.circle.read().expect("circle").own_profile().cloned()
    }

    pub async fn decline(&self, person: PersonId) -> Result<(), Error> {
        let answered = self.shared.change(|circle| circle.answer_ask(&person, now()));
        let (_, list, _, _) = answered.ok_or_else(|| Error::Refused("no open request from them".into()))?;
        let _ = self.deliver_to(&list, &Wire::Message(Message::Decline)).await;
        Ok(())
    }

    pub async fn post(&self, person: PersonId, body: &[u8]) -> Result<(), Error> {
        self.usable()?;
        if body.len() > MAX_LETTER {
            return Err(Error::Publish("a letter is too long".into()));
        }
        let outbox = self.shared.change(|circle| circle.queue_letter(&person, body.to_vec(), now()));
        let outbox = outbox.ok_or_else(|| Error::Stream("not a friend".into()))?;
        if let Some(session) = self.live(&person)
            && write(&session, &Wire::Letters(outbox.clone())).await.is_ok()
        {
            return Ok(());
        }
        if let (Some(records), Some(pair)) = (&self.records, self.circle().pair(&person)) {
            let _ = records.post(&pair, &self.id(), &outbox).await;
        }
        Ok(())
    }

    pub async fn collect(&self) -> Vec<(PersonId, Letter)> {
        let Some(records) = &self.records else {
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
                    let new = self.shared.change(|circle| circle.receive_letters(&person, device, letters));
                    fresh.extend(new.into_iter().map(|letter| (person, letter)));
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
        self.say_farewells().await;
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for person in friends {
            let _ = self.reach(&person).await;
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
