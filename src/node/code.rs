use serde::{Deserialize, Serialize};

use super::*;
use crate::{Fields, FriendCode, records::PERIOD};

#[derive(Serialize, Deserialize)]
struct Card {
    version: u8,
    person: Vec<u8>,
    device: EndpointId,
    ticket: [u8; 32],
    name: String,
    fields: Fields,
    signature: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FoundByCode {
    pub invite: Invite,
    pub name: String,
    pub fields: Fields,
}

pub(super) type Shown = Option<(String, Fields)>;

fn signed(code: &FriendCode, period: u64, card: &Card) -> Vec<u8> {
    postcard::to_stdvec(&("burrow friend card", code, period, &card.person, &card.device, &card.ticket, &card.name, &card.fields))
        .expect("encodes")
}

pub(super) fn shown(shared: &Shared) -> Shown {
    let profile = shared.circle.read().expect("circle").own_profile().cloned()?;
    let fields = shared.circle.read().expect("circle").notes().fields.clone().map(|(_, f)| f).unwrap_or_default();
    (!profile.name.is_empty()).then_some((profile.name, fields))
}

pub(super) async fn publish_card(endpoint: &Endpoint, records: &Records, shared: &Shared, shown: &Shown) -> bool {
    let (Some((name, fields)), Some(person)) = (shown.clone(), shared.local().list.as_ref().map(DeviceList::person)) else {
        return true;
    };
    let live = shared.circle.read().expect("circle").live_ticket(now());
    let ticket = match live {
        Some(ticket) => ticket,
        None => shared.change(|circle| circle.ticket(now())),
    };
    let (code, period) = (person.code(), now() / PERIOD);
    let mut card = Card { version: 2, person: person.to_bytes(), device: endpoint.id(), ticket, name, fields, signature: Vec::new() };
    card.signature = endpoint.secret_key().sign(&signed(&code, period, &card)).to_bytes().to_vec();
    let value = postcard::to_stdvec(&card).expect("encodes");
    records.publish(&RecordKey::code(&code, period), &value).await.is_ok()
}

fn read(code: &FriendCode, period: u64, value: &[u8]) -> Option<FoundByCode> {
    let card: Card = crate::strict(value)?;
    let person = PersonId::from_bytes(&card.person)?;
    let signature = iroh::Signature::from_bytes(card.signature.as_slice().try_into().ok()?);
    if card.version != 2
        || crate::check_fields(&card.fields).is_err()
        || person.code() != *code
        || card.device.verify(&signed(code, period, &card), &signature).is_err()
    {
        return None;
    }
    let invite = Invite { person, device: card.device, ticket: card.ticket };
    Some(FoundByCode { invite, name: card.name, fields: card.fields })
}

impl Node {
    pub async fn find_by_code(&self, text: &str) -> Result<FoundByCode, Error> {
        let code = crate::read_code(text).ok_or_else(|| Error::Refused("a friend code has 16 letters and digits".into()))?;
        if self.person().is_some_and(|me| me.code() == code) {
            return Err(Error::Refused("that is your own friend code".into()));
        }
        let records = self.records().ok_or_else(|| Error::Refused("finding by code needs the DHT or Nostr relays".into()))?;
        let today = now() / PERIOD;
        for period in [today, today.saturating_sub(1)] {
            let Some(value) = records.read(&RecordKey::code(&code, period)).await else { continue };
            let Some(found) = read(&code, period, &value) else { continue };
            if self.circle().friend(&found.invite.person).is_some() {
                return Err(Error::Refused("you are already friends".into()));
            }
            self.check_card(&found.invite).await?;
            return Ok(found);
        }
        Err(Error::Refused("no one found with that code; check it, or ask for an invite link".into()))
    }
}

#[cfg(test)]
#[path = "code_tests.rs"]
mod tests;
