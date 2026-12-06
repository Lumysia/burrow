use super::*;

const ASKS_PER_INVITE: u32 = 10;
const ASK_WINDOW: Duration = Duration::from_secs(10 * 60);

impl Node {
    pub async fn block(&self, person: PersonId) -> Result<(), Error> {
        if self.person() == Some(person) {
            return Err(Error::Refused("that is you".into()));
        }
        if self.circle().friend(&person).is_some() {
            self.remove(person).await?;
        }
        let muted = self.circle().muted(&person);
        self.shared.change(|circle| circle.mark(person, true, muted, now()));
        Ok(())
    }

    pub fn unblock(&self, person: PersonId) {
        let muted = self.circle().muted(&person);
        self.shared.change_if(|circle| circle.mark(person, false, muted, now()));
    }

    pub fn mute(&self, person: PersonId, muted: bool) {
        let blocked = self.circle().blocked(&person);
        self.shared.change_if(|circle| circle.mark(person, blocked, muted, now()));
    }

    pub fn new_invite(&self, uses: Option<u32>, life: Option<u64>) -> Option<Invite> {
        let person = self.person()?;
        let life = life.unwrap_or(crate::circle::TICKET_LIFE);
        let ticket = self.shared.change(|circle| circle.new_ticket(uses, life, now()));
        Some(Invite { person, device: self.id(), ticket })
    }

    pub fn invites(&self) -> Vec<(crate::InviteState, Invite)> {
        let Some(person) = self.person() else { return Vec::new() };
        let device = self.id();
        self.circle()
            .invites(now())
            .into_iter()
            .map(|state| (Invite { person, device, ticket: state.secret }, state))
            .map(|(i, s)| (s, i))
            .collect()
    }

    pub fn revoke_invite(&self, id: &str) -> Result<(), Error> {
        let mut revoked = false;
        self.shared.change_if(|circle| {
            revoked = circle.revoke_ticket(id);
            revoked
        });
        if revoked { Ok(()) } else { Err(Error::Refused(format!("no open invite {id}"))) }
    }
}

impl Shared {
    pub(super) fn blocked_peer(&self, peer: &Peer) -> bool {
        peer.person().is_some_and(|person| self.circle.read().expect("circle").blocked(&person))
    }

    pub(super) fn take_ticket(&self, ticket: &[u8; 32], person: PersonId) -> bool {
        {
            let mut asked = self.invite_asks.lock().expect("invite asks");
            let entry = asked.entry(*ticket).or_insert((std::time::Instant::now(), 0));
            if entry.0.elapsed() > ASK_WINDOW {
                *entry = (std::time::Instant::now(), 0);
            }
            if entry.1 >= ASKS_PER_INVITE {
                return false;
            }
            entry.1 += 1;
        }
        let mut taken = false;
        self.change_if(|circle| {
            let revision = circle.revision();
            taken = circle.use_ticket(ticket, person, now());
            circle.revision() != revision
        });
        taken
    }
}
