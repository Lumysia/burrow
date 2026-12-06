use super::*;

impl Node {
    pub fn invite(&self) -> Option<Invite> {
        let person = self.person()?;
        let ticket = self.shared.change(|circle| circle.ticket(now()));
        Some(Invite { person, device: self.id(), ticket })
    }

    pub async fn request(&self, invite: &Invite, name: String) -> Result<(), Error> {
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
        let (finding, half) = {
            let circle = self.shared.circle.read().expect("circle");
            (*circle.finding(), circle.half())
        };
        self.shared.asked.lock().expect("asked").insert(invite.person, half);
        write(&session, &Wire::Request { name, ticket: invite.ticket, finding, half }).await
    }

    pub async fn accept(&self, person: PersonId, name: String) -> Result<(), Error> {
        let asking =
            self.shared.asking.lock().expect("asking").remove(&person).ok_or_else(|| Error::Stream("no request from them".into()))?;
        let half = self.shared.circle.read().expect("circle").half();
        let finding = self.shared.change(|circle| {
            circle.add(asking.name, asking.list, half, Some((asking.finding, asking.half)));
            *circle.finding()
        });
        self.deliver(&person, &Wire::Accept { name, finding, half }).await
    }

    pub async fn decline(&self, person: PersonId) -> Result<(), Error> {
        let asking =
            self.shared.asking.lock().expect("asking").remove(&person).ok_or_else(|| Error::Stream("no request from them".into()))?;
        self.deliver_to(&asking.list, &Wire::Message(Message::Decline)).await
    }

    pub async fn post(&self, person: PersonId, body: &[u8]) -> Result<(), Error> {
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
        let records = self.records.as_ref().ok_or_else(|| Error::Publish("the friend is away and the DHT is off".into()))?;
        let pair = self.circle().friend(&person).map(|f| f.pair).ok_or_else(|| Error::Stream("not a friend".into()))?;
        records.post(&pair, &self.id(), &outbox).await
    }

    pub async fn collect(&self) -> Vec<(PersonId, Letter)> {
        let Some(records) = &self.records else {
            return Vec::new();
        };
        let friends: Vec<(PersonId, [u8; 32], DeviceList)> = self.circle().friends().map(|(p, f)| (*p, f.pair, f.list.clone())).collect();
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
        let friend = friend.ok_or_else(|| Error::Stream("not a friend".into()))?;
        let sent = self.deliver_to(&friend.list, &Wire::Message(Message::Remove)).await;
        self.shared.change(|circle| {
            circle.remove(&person);
            circle.rotate_finding();
        });
        let friends: Vec<PersonId> = self.circle().friends().map(|(p, _)| *p).collect();
        for person in friends {
            let _ = self.reach(&person).await;
        }
        sent
    }
}
