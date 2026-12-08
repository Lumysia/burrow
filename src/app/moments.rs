use std::collections::BTreeMap;
use std::sync::Arc;

use iroh::EndpointId;
use serde::{Deserialize, Serialize};

use super::events::BurrowEvent;
use super::groups::{data_id, group_id, read_data_id};
use super::storage::{StorageKind, Store, keys};
use super::{App, circle::person};
use crate::groups::{DataId, GroupId, Payload};
use crate::{Attachment, Error, MomentNote, NoteWhat, PersonId};

pub const KEEP_MOMENTS: u64 = 30 * 24 * 60 * 60;

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum MomentAudience {
    Friends { people: Vec<String> },
    Group { group: String },
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct MomentComment {
    pub by: String,
    pub sent: u64,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct MomentInfo {
    pub moment: Vec<u8>,
    pub owner: String,
    pub mine: bool,
    pub sent: u64,
    pub text: String,
    pub attachments: Vec<Attachment>,
    pub group: Option<String>,
    pub comments: Vec<MomentComment>,
    pub likes: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Moment {
    id: Vec<u8>,
    owner: PersonId,
    sent: u64,
    text: String,
    attachments: Vec<Attachment>,
    group: Option<GroupId>,
    audience: Vec<PersonId>,
    relayer: Option<EndpointId>,
    comments: Vec<(PersonId, u64, String)>,
    likes: BTreeMap<PersonId, (u64, bool)>,
}

pub(crate) struct Moments {
    held: BTreeMap<Vec<u8>, Moment>,
}

impl Moments {
    pub(crate) fn named(&self, hashes: &std::collections::HashSet<Vec<u8>>) -> Vec<Vec<u8>> {
        self.held.values().flat_map(|m| &m.attachments).filter(|a| hashes.contains(&a.hash)).map(|a| a.hash.clone()).collect()
    }
}

fn key(id: &[u8]) -> String {
    keys::moment(&data_encoding::HEXLOWER.encode(id))
}

impl Moments {
    pub(crate) async fn load(store: &Store) -> Result<Self, Error> {
        let unreadable = || Error::Storage("the saved moments do not read".into());
        let mut held = BTreeMap::new();
        if let Some(bytes) = store.get(keys::MOMENT_INDEX).await? {
            let index: Vec<Vec<u8>> = crate::strict(&bytes).ok_or_else(unreadable)?;
            for id in index {
                if let Some(bytes) = store.get(&key(&id)).await? {
                    held.insert(id, crate::strict::<Moment>(&bytes).ok_or_else(unreadable)?);
                }
            }
        }
        Ok(Self { held })
    }
}

enum Change {
    Posted { text: String, attachments: Vec<Attachment> },
    Commented(String),
    Liked(bool),
    Deleted,
}

impl Moment {
    fn info(&self, me: Option<PersonId>) -> MomentInfo {
        MomentInfo {
            moment: self.id.clone(),
            owner: self.owner.to_text(),
            mine: Some(self.owner) == me,
            sent: self.sent,
            text: self.text.clone(),
            attachments: self.attachments.clone(),
            group: self.group.map(|group| group.to_text()),
            comments: self
                .comments
                .iter()
                .map(|(by, sent, text)| MomentComment { by: by.to_text(), sent: *sent, text: text.clone() })
                .collect(),
            likes: self.likes.iter().filter(|(_, (_, liked))| *liked).map(|(by, _)| by.to_text()).collect(),
        }
    }

    fn take(&mut self, by: PersonId, sent: u64, change: Change) -> bool {
        match change {
            Change::Posted { .. } | Change::Deleted => false,
            Change::Commented(text) => {
                if self.comments.iter().any(|(who, at, said)| *who == by && *at == sent && *said == text) {
                    return false;
                }
                self.comments.push((by, sent, text));
                self.comments.sort_by_key(|(_, at, _)| *at);
                true
            }
            Change::Liked(liked) => {
                if self.likes.get(&by).is_some_and(|(at, _)| *at > sent) {
                    return false;
                }
                self.likes.insert(by, (sent, liked)) != Some((sent, liked))
            }
        }
    }
}

fn moment_id(bytes: &[u8]) -> Result<[u8; 16], Error> {
    bytes.try_into().map_err(|_| Error::Refused("not a moment of friends".into()))
}

impl App {
    pub async fn moments(&self, before: Option<u64>, limit: u32) -> Vec<MomentInfo> {
        let me = self.node.person();
        let moments = self.moments.lock().await;
        let mut found: Vec<&Moment> = moments.held.values().filter(|m| before.is_none_or(|before| m.sent < before)).collect();
        found.sort_by_key(|m| std::cmp::Reverse((m.sent, m.id.clone())));
        found.into_iter().take(limit as usize).map(|m| m.info(me)).collect()
    }

    pub async fn post_moment(&self, text: String, attachments: Vec<Attachment>, audience: MomentAudience) -> Result<MomentInfo, Error> {
        let me = self.node.person().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        if text.len() > crate::MAX_TEXT || attachments.len() > crate::MAX_ATTACHMENTS {
            return Err(Error::Refused("the moment is too long".into()));
        }
        let moment = match audience {
            MomentAudience::Group { group } => {
                let payload = Payload::Post { text: text.clone(), attachments: attachments.clone() };
                let id = self.send_group_payload(&group, payload).await?;
                Moment {
                    id: data_id(id),
                    owner: me,
                    sent: crate::now(),
                    text,
                    attachments,
                    group: Some(group_id(&group)?),
                    audience: Vec::new(),
                    relayer: None,
                    comments: Vec::new(),
                    likes: BTreeMap::new(),
                }
            }
            MomentAudience::Friends { people } => {
                let audience: Vec<PersonId> = if people.is_empty() {
                    self.node.circle().friends().map(|(person, _)| *person).collect()
                } else {
                    people.iter().map(|who| person(who)).collect::<Result<_, _>>()?
                };
                let id: [u8; 16] = crate::suite::random();
                let note = self.node.sign_note(id, me, NoteWhat::Post { text: text.clone(), attachments: attachments.clone() })?;
                let moment = Moment {
                    id: id.to_vec(),
                    owner: me,
                    sent: crate::now(),
                    text,
                    attachments,
                    group: None,
                    audience: audience.clone(),
                    relayer: Some(self.node.id()),
                    comments: Vec::new(),
                    likes: BTreeMap::new(),
                };
                self.keep_moment(&moment).await?;
                for (index, friend) in audience.into_iter().enumerate() {
                    self.node.send_notes(friend, vec![note.clone()], index == 0).await?;
                }
                return Ok(moment.info(Some(me)));
            }
        };
        self.keep_moment(&moment).await?;
        Ok(moment.info(Some(me)))
    }

    pub async fn comment_moment(&self, moment: Vec<u8>, text: String) -> Result<(), Error> {
        if text.len() > crate::MAX_TEXT {
            return Err(Error::Refused("the comment is too long".into()));
        }
        self.react(moment, NoteWhat::Comment { text }).await
    }

    pub async fn like_moment(&self, moment: Vec<u8>, liked: bool) -> Result<(), Error> {
        self.react(moment, if liked { NoteWhat::Like } else { NoteWhat::Unlike }).await
    }

    pub async fn delete_moment(&self, moment: Vec<u8>) -> Result<(), Error> {
        self.react(moment, NoteWhat::Delete).await
    }

    async fn react(&self, id: Vec<u8>, what: NoteWhat) -> Result<(), Error> {
        let me = self.node.person().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        let moment = self.moments.lock().await.held.get(&id).cloned().ok_or_else(|| Error::Refused("no such moment".into()))?;
        if matches!(what, NoteWhat::Delete) && moment.owner != me {
            return Err(Error::Refused("only its author deletes a moment".into()));
        }
        if let Some(group) = moment.group {
            let on = read_data_id(&id)?;
            let payload = match what {
                NoteWhat::Comment { text } => Payload::Comment { on, text },
                NoteWhat::Like => Payload::Like { on },
                NoteWhat::Unlike => Payload::Unlike { on },
                NoteWhat::Delete => Payload::Delete { on },
                NoteWhat::Post { .. } => return Err(Error::Refused("not a reaction".into())),
            };
            let data = self.send_group_payload(&group.to_text(), payload.clone()).await?;
            self.take_group_moment(group, data, me, crate::now(), payload).await;
            return Ok(());
        }
        let note = self.node.sign_note(moment_id(&id)?, moment.owner, what.clone())?;
        if moment.owner == me {
            for friend in &moment.audience {
                self.node.send_notes(*friend, vec![note.clone()], false).await?;
            }
        } else {
            self.node.send_notes(moment.owner, vec![note.clone()], true).await?;
        }
        let me_text = me.to_text();
        let device = self.node.id().to_z32();
        self.take_notes(vec![MomentNote {
            moment: id,
            owner: moment.owner.to_text(),
            by: me_text,
            device,
            sent: crate::now(),
            what,
            note,
        }])
        .await;
        Ok(())
    }

    pub(crate) async fn take_notes(&self, notes: Vec<MomentNote>) {
        let me = self.node.person();
        let mut changed = Vec::new();
        let mut gone = Vec::new();
        let mut relays: Vec<(PersonId, Vec<u8>)> = Vec::new();
        {
            let mut moments = self.moments.lock().await;
            for note in notes {
                let (Some(owner), Some(by)) = (PersonId::from_text(&note.owner), PersonId::from_text(&note.by)) else { continue };
                if self.node.circle().blocked(&by) {
                    continue;
                }
                let id = note.moment.clone();
                let change = match note.what.clone() {
                    NoteWhat::Post { text, attachments } => Change::Posted { text, attachments },
                    NoteWhat::Comment { text } => Change::Commented(text),
                    NoteWhat::Like => Change::Liked(true),
                    NoteWhat::Unlike => Change::Liked(false),
                    NoteWhat::Delete => Change::Deleted,
                };
                match change {
                    Change::Posted { text, attachments } => {
                        if moments.held.contains_key(&id) || note.sent + KEEP_MOMENTS < crate::now() {
                            continue;
                        }
                        let relayer = (Some(owner) == me).then(|| iroh::EndpointId::from_z32(&note.device).ok()).flatten();
                        moments.held.insert(
                            id.clone(),
                            Moment {
                                id: id.clone(),
                                owner,
                                sent: note.sent,
                                text,
                                attachments,
                                group: None,
                                audience: Vec::new(),
                                relayer,
                                comments: Vec::new(),
                                likes: BTreeMap::new(),
                            },
                        );
                        changed.push(id);
                    }
                    Change::Deleted => {
                        if moments.held.get(&id).is_some_and(|m| m.owner == by) {
                            moments.held.remove(&id);
                            gone.push(id);
                        }
                    }
                    change => {
                        let Some(moment) = moments.held.get_mut(&id) else { continue };
                        if moment.owner != owner || !moment.take(by, note.sent, change) {
                            continue;
                        }
                        if Some(owner) == me && moment.relayer == Some(self.node.id()) && Some(by) != me {
                            relays
                                .extend(moment.audience.iter().filter(|friend| **friend != by).map(|friend| (*friend, note.note.clone())));
                        }
                        changed.push(id);
                    }
                }
            }
        }
        for (friend, note) in relays {
            if let Err(error) = self.node.send_notes(friend, vec![note], false).await {
                self.trouble(error);
            }
        }
        self.settle_moments(changed, gone).await;
    }

    pub(crate) async fn take_group_moment(&self, group: GroupId, id: DataId, author: PersonId, sent: u64, payload: Payload) {
        let mut changed = Vec::new();
        let mut gone = Vec::new();
        {
            let mut moments = self.moments.lock().await;
            match payload {
                Payload::Post { text, attachments } => {
                    let key = data_id(id);
                    if !moments.held.contains_key(&key) && sent + KEEP_MOMENTS >= crate::now() {
                        moments.held.insert(
                            key.clone(),
                            Moment {
                                id: key.clone(),
                                owner: author,
                                sent,
                                text,
                                attachments,
                                group: Some(group),
                                audience: Vec::new(),
                                relayer: None,
                                comments: Vec::new(),
                                likes: BTreeMap::new(),
                            },
                        );
                        changed.push(key);
                    }
                }
                Payload::Comment { on, text } => changed.extend(touch(&mut moments, group, on, author, sent, Change::Commented(text))),
                Payload::Like { on } => changed.extend(touch(&mut moments, group, on, author, sent, Change::Liked(true))),
                Payload::Unlike { on } => changed.extend(touch(&mut moments, group, on, author, sent, Change::Liked(false))),
                Payload::Delete { on } => {
                    let key = data_id(on);
                    if moments.held.get(&key).is_some_and(|m| m.group == Some(group) && m.owner == author) {
                        moments.held.remove(&key);
                        gone.push(key);
                    }
                }
                Payload::Info { .. } | Payload::Message { .. } | Payload::Retract { .. } | Payload::Edit { .. } | Payload::Read { .. } => {}
            }
        }
        self.settle_moments(changed, gone).await;
    }

    async fn settle_moments(&self, changed: Vec<Vec<u8>>, gone: Vec<Vec<u8>>) {
        let me = self.node.person();
        let infos: Vec<MomentInfo> = {
            let moments = self.moments.lock().await;
            for id in &changed {
                if let Some(moment) = moments.held.get(id) {
                    self.ground.store.later(&key(id), postcard::to_stdvec(moment).expect("encodes"), StorageKind::State);
                }
            }
            for id in &gone {
                self.ground.store.later_delete(&key(id));
            }
            self.save_moment_index(&moments);
            changed.iter().filter_map(|id| moments.held.get(id)).map(|m| m.info(me)).collect()
        };
        if let Err(error) = self.ground.store.flush().await {
            self.trouble(error);
        }
        for moment in infos {
            self.emit(BurrowEvent::Moment { moment });
        }
        for moment in gone {
            self.emit(BurrowEvent::MomentDeleted { moment });
        }
    }

    async fn keep_moment(&self, moment: &Moment) -> Result<(), Error> {
        let mut moments = self.moments.lock().await;
        moments.held.insert(moment.id.clone(), moment.clone());
        self.ground.store.now(&key(&moment.id), postcard::to_stdvec(moment).expect("encodes"), StorageKind::State).await?;
        self.save_moment_index(&moments);
        Ok(())
    }

    fn save_moment_index(&self, moments: &Moments) {
        let index: Vec<&Vec<u8>> = moments.held.keys().collect();
        self.ground.store.later(keys::MOMENT_INDEX, postcard::to_stdvec(&index).expect("encodes"), StorageKind::State);
    }

    pub(crate) async fn prune_moments(&self, now: u64) {
        let mut moments = self.moments.lock().await;
        let old: Vec<Vec<u8>> = moments.held.values().filter(|m| m.sent + KEEP_MOMENTS < now).map(|m| m.id.clone()).collect();
        if old.is_empty() {
            return;
        }
        for id in &old {
            moments.held.remove(id);
            self.ground.store.later_delete(&key(id));
        }
        self.save_moment_index(&moments);
    }
}

fn touch(moments: &mut Moments, group: GroupId, on: DataId, by: PersonId, sent: u64, change: Change) -> Option<Vec<u8>> {
    let key = data_id(on);
    let moment = moments.held.get_mut(&key).filter(|m| m.group == Some(group))?;
    moment.take(by, sent, change).then_some(key)
}

pub(crate) async fn take_message(app: &Arc<App>, id: Vec<u8>, notes: Vec<MomentNote>) {
    app.take_notes(notes).await;
    app.node.confirm(&[id]).await;
}
