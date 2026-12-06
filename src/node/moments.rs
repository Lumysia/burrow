use serde::{Deserialize, Serialize};

use super::*;
use crate::items::Opened;
use crate::suite::Tagged;

pub(super) const MOMENTS: u16 = 2;
const NOTE: &str = "moment note";
const NOTES_BUDGET: usize = 24 * 1024;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum NoteWhat {
    Post { text: String, attachments: Vec<crate::Attachment> },
    Comment { text: String },
    Like,
    Unlike,
    Delete,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct NoteBody {
    moment: [u8; 16],
    owner: PersonId,
    by: PersonId,
    device: EndpointId,
    sent: u64,
    what: NoteWhat,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Note {
    body: NoteBody,
    signature: Tagged,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct MomentNote {
    pub moment: Vec<u8>,
    pub owner: String,
    pub by: String,
    pub device: String,
    pub sent: u64,
    pub what: NoteWhat,
    pub note: Vec<u8>,
}

fn signed(body: &NoteBody) -> Vec<u8> {
    postcard::to_stdvec(body).expect("a note encodes")
}

pub(super) fn attachments(content: &[u8]) -> Vec<crate::seeds::BlobRef> {
    let Some(notes) = crate::strict::<Vec<Note>>(content) else { return Vec::new() };
    notes
        .iter()
        .filter_map(|note| match &note.body.what {
            NoteWhat::Post { attachments, .. } => Some(attachments),
            _ => None,
        })
        .flatten()
        .filter_map(|a| Some((<[u8; 32]>::try_from(a.hash.as_slice()).ok()?, crate::attachments::sealed_size(a.size)?)))
        .collect()
}

impl Shared {
    fn note_signer(&self, by: &PersonId, device: &EndpointId) -> Option<crate::suite::VerifyingKey> {
        let own = self.local().list?;
        let list = if own.person() == *by { own } else { self.circle.read().expect("circle").friend(by)?.list.clone() };
        list.find(device).map(|entry| entry.device.signing.clone())
    }

    pub(super) fn moment_notes(&self, opened: &Opened) -> Option<Vec<MomentNote>> {
        let notes: Vec<Note> = crate::strict(&opened.content)?;
        Some(
            notes
                .into_iter()
                .filter(|note| {
                    let body = &note.body;
                    let carried = body.by == opened.from || body.owner == opened.from;
                    let posted = !matches!(body.what, NoteWhat::Post { .. } | NoteWhat::Delete) || body.by == body.owner;
                    carried
                        && posted
                        && self
                            .note_signer(&body.by, &body.device)
                            .is_some_and(|key| key.verify(NOTE, &signed(body), &note.signature).is_ok())
                })
                .map(|note| MomentNote {
                    moment: note.body.moment.to_vec(),
                    owner: note.body.owner.to_text(),
                    by: note.body.by.to_text(),
                    device: note.body.device.to_z32(),
                    sent: note.body.sent,
                    what: note.body.what.clone(),
                    note: postcard::to_stdvec(&note).expect("a note encodes"),
                })
                .collect(),
        )
    }
}

impl Node {
    pub fn sign_note(&self, moment: [u8; 16], owner: PersonId, what: NoteWhat) -> Result<Vec<u8>, Error> {
        let by = self.person().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        let body = NoteBody { moment, owner, by, device: self.id(), sent: now(), what };
        let signature = self.shared.local().device.sign(NOTE, &signed(&body));
        Ok(postcard::to_stdvec(&Note { body, signature }).expect("a note encodes"))
    }

    pub async fn send_notes(self: &Arc<Self>, to: PersonId, notes: Vec<Vec<u8>>, own: bool) -> Result<(), Error> {
        let notes: Vec<Note> = notes
            .iter()
            .map(|bytes| crate::strict(bytes).ok_or_else(|| Error::Refused("not a moment note".into())))
            .collect::<Result<_, _>>()?;
        for batch in crate::messages::batches_within(notes, NOTES_BUDGET) {
            let content = postcard::to_stdvec(&batch).expect("notes encode");
            self.send_item(to, MOMENTS, content, own).await?;
        }
        Ok(())
    }
}
