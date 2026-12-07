use std::{path::Path, sync::Arc};

use burrow::{
    Attachment, EVERYONE, PushTarget, RecordKey, Room,
    app::{App, BurrowLinkUi},
};
use serde_json::{Value, json};
use tokio::sync::Mutex;

use crate::{
    inbox::{Inbox, entry, hex},
    wire::Request,
};

pub struct Daemon {
    pub app: Arc<App>,
    pub inbox: Arc<Inbox>,
    pub room_events: Arc<Inbox>,
    pub listening: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

fn id16(text: &str) -> Result<Vec<u8>, String> {
    let bytes = data_encoding::HEXLOWER_PERMISSIVE.decode(text.trim().as_bytes()).map_err(|_| format!("not a message id: {text}"))?;
    if bytes.len() != 16 {
        return Err(format!("not a message id: {text}"));
    }
    Ok(bytes)
}

pub fn attachment(text: &str) -> Result<Attachment, String> {
    let bytes =
        data_encoding::BASE32_NOPAD.decode(text.trim().to_uppercase().as_bytes()).map_err(|_| "not an attachment id".to_string())?;
    postcard::from_bytes(&bytes).map_err(|_| "not an attachment id".to_string())
}

fn push_target(url: &str) -> Result<PushTarget, String> {
    match url.split_once(':') {
        Some(("ntfy", rest)) => Ok(PushTarget::Ntfy { url: rest.to_string() }),
        Some(("webhook", rest)) => Ok(PushTarget::Webhook { url: rest.to_string() }),
        Some(("unifiedpush", rest)) => Ok(PushTarget::UnifiedPush { url: rest.to_string() }),
        _ => Err(format!("a push target is ntfy:<url>, webhook:<url> or unifiedpush:<url>, not {url}")),
    }
}

fn endpoint(text: &str) -> Result<iroh::EndpointId, String> {
    let text = text.trim();
    iroh::EndpointId::from_z32(text).or_else(|_| text.parse::<iroh::EndpointId>()).map_err(|_| format!("not a device id: {text}"))
}

fn room_secret(secret: &str) -> [u8; 32] {
    RecordKey::room("burrow cli room", secret).secret()
}

struct Shown {
    words: std::sync::Mutex<Vec<String>>,
    to: tokio::sync::mpsc::UnboundedSender<Vec<String>>,
}

#[async_trait::async_trait]
impl BurrowLinkUi for Shown {
    fn show_code(&self, _code: String, _link: String) {}

    async fn confirm_words(&self, words: Vec<String>) -> bool {
        *self.words.lock().expect("words") = words.clone();
        let _ = self.to.send(words);
        true
    }
}

pub async fn attach_files(node: &burrow::Node, paths: Vec<String>) -> Result<Vec<Attachment>, String> {
    let mut attachments = Vec::new();
    for path in paths {
        let path = Path::new(&path);
        if path.is_dir() {
            return Err(format!("{} is a directory; attach files", path.display()));
        }
        if !path.is_file() {
            return Err(format!("{}: no such file", path.display()));
        }
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        attachments.push(node.attach_file(path, name, String::new(), None).await.map_err(text)?);
    }
    Ok(attachments)
}

pub fn text<E: std::fmt::Display>(error: E) -> String {
    error.to_string()
}

impl Daemon {
    pub async fn device_link(
        &self,
        target: String,
        label: String,
        keeper: bool,
        to: tokio::sync::mpsc::UnboundedSender<Vec<String>>,
    ) -> Result<Value, String> {
        let shown = Arc::new(Shown { words: std::sync::Mutex::default(), to });
        let list = self.app.add_device(&target, label, None, keeper, shown.clone()).await.map_err(text)?;
        let words = shown.words.lock().expect("words").clone();
        Ok(json!({ "words": words, "version": list.version(), "keeper_moved": keeper }))
    }

    pub async fn act(&self, request: Request) -> Result<Value, String> {
        let app = &self.app;
        let node = app.network();
        match request {
            Request::Status => {
                let me = app.me().map_err(text)?;
                let address = data_encoding::BASE32_NOPAD.encode(&postcard::to_stdvec(&node.addr()).expect("encodes")).to_lowercase();
                Ok(json!({
                    "person": me.person,
                    "device": me.device,
                    "keeper": me.keeper,
                    "holds_root": me.holds_root,
                    "removed": me.removed,
                    "address": address,
                    "friends": app.friends().len(),
                    "storage_used": node.storage_used().await.map_err(text)?,
                }))
            }
            Request::Devices => {
                let version = node.own_list().map(|l| l.version()).unwrap_or_default();
                let devices: Vec<Value> = app
                    .devices()
                    .into_iter()
                    .map(|d| json!({ "device": d.device, "label": d.label, "this": d.this, "keeper": d.keeper }))
                    .collect();
                Ok(json!({ "version": version, "devices": devices }))
            }
            Request::DeviceRemove { endpoint } => {
                app.remove_device(&endpoint).await.map_err(text)?;
                Ok(json!({ "removed": endpoint }))
            }
            Request::DeviceRename { endpoint, label } => {
                app.rename_device(&endpoint, label.clone()).map_err(text)?;
                Ok(json!({ "renamed": endpoint, "label": label }))
            }
            Request::Invite { uses: None, days: None } => Ok(json!({ "invite": app.invite().map_err(text)? })),
            Request::Invite { uses, days } => {
                let invite = app.new_invite(uses, days).await.map_err(text)?;
                Ok(json!({ "invite": invite.link, "id": invite.id, "uses": invite.uses, "expires": invite.expires }))
            }
            Request::Invites => {
                let open: Vec<Value> = app
                    .invites()
                    .into_iter()
                    .map(|i| json!({ "id": i.id, "invite": i.link, "uses": i.uses, "used": i.used, "expires": i.expires }))
                    .collect();
                Ok(json!({ "invites": open }))
            }
            Request::Revoke { id } => {
                app.revoke_invite(&id).await.map_err(text)?;
                Ok(json!({ "revoked": id }))
            }
            Request::Block { person } => {
                app.block(&person).await.map_err(text)?;
                Ok(json!({ "blocked": person }))
            }
            Request::Unblock { person } => {
                app.unblock(&person).await.map_err(text)?;
                Ok(json!({ "unblocked": person }))
            }
            Request::Mute { person, muted } => {
                app.mute(&person, muted).await.map_err(text)?;
                Ok(json!({ "muted": muted, "person": person }))
            }
            Request::Blocked => {
                let marks: Vec<Value> =
                    app.marks().into_iter().map(|m| json!({ "person": m.person, "blocked": m.blocked, "muted": m.muted })).collect();
                Ok(json!({ "people": marks }))
            }
            Request::Ask { invite } => Ok(json!({ "asked": app.request(&invite).await.map_err(text)? })),
            Request::Profile { name } => {
                if let Some(name) = name {
                    let avatar = match app.own_profile().map(|p| p.avatar) {
                        Some(burrow::Avatar::Picture { hash }) => match app.picture(&hash).await.map_err(text)? {
                            Some(bytes) => burrow::app::NewAvatar::Picture { bytes },
                            None => burrow::app::NewAvatar::Animal { name: burrow::app::ANIMALS[0].into() },
                        },
                        Some(burrow::Avatar::Animal { name }) => {
                            burrow::app::NewAvatar::Animal { name: burrow::app::animal(&name).unwrap_or(burrow::app::ANIMALS[0]).into() }
                        }
                        None => burrow::app::NewAvatar::Animal { name: burrow::app::ANIMALS[0].into() },
                    };
                    app.set_profile(name, avatar).await.map_err(text)?;
                }
                let profile = app.own_profile();
                let avatar = profile.as_ref().map(|p| match &p.avatar {
                    burrow::Avatar::Animal { name } => json!({ "animal": name }),
                    burrow::Avatar::Picture { hash } => json!({ "picture": data_encoding::HEXLOWER.encode(hash) }),
                });
                Ok(json!({ "name": profile.map(|p| p.name), "avatar": avatar }))
            }
            Request::Name { person, name } => {
                app.rename_friend(&person, name.clone()).map_err(text)?;
                Ok(json!({ "person": person, "name": name }))
            }
            Request::Requests => {
                let open: Vec<Value> = app.requests().into_iter().map(|r| json!({ "from": r.person, "name": r.name })).collect();
                Ok(json!({ "requests": open }))
            }
            Request::Accept { person } => {
                app.accept(&person).await.map_err(text)?;
                Ok(json!({ "accepted": person }))
            }
            Request::Decline { person } => {
                app.decline(&person).await.map_err(text)?;
                Ok(json!({ "declined": person }))
            }
            Request::Remove { person } => {
                app.remove(&person).await.map_err(text)?;
                Ok(json!({ "removed": person }))
            }
            Request::Friends => {
                let friends: Vec<Value> = app
                    .friends()
                    .into_iter()
                    .map(|f| {
                        json!({
                            "person": f.person,
                            "name": f.name,
                            "profile": f.profile.map(|p| p.name),
                            "devices": f.devices,
                            "keys_ready": f.keys_ready,
                            "muted": f.muted,
                        })
                    })
                    .collect();
                Ok(json!({ "friends": friends }))
            }
            Request::Send { person, text: words, reply, attach } => {
                if words.is_empty() && attach.is_empty() {
                    return Err("which text? (or --attach a file)".into());
                }
                let attachments = attach_files(node, attach).await?;
                let reply = reply.as_deref().map(id16).transpose()?;
                let sent = app.send(&person, words, reply, attachments).await.map_err(text)?;
                Ok(json!({ "id": hex(&sent.id), "seq": sent.seq }))
            }
            Request::Groups
            | Request::GroupCreate { .. }
            | Request::GroupMembers { .. }
            | Request::GroupAdd { .. }
            | Request::GroupRemove { .. }
            | Request::GroupRole { .. }
            | Request::GroupLeave { .. }
            | Request::GroupRename { .. }
            | Request::GroupSay { .. }
            | Request::Moments { .. }
            | Request::MomentPost { .. }
            | Request::MomentComment { .. }
            | Request::MomentLike { .. }
            | Request::MomentDelete { .. } => self.act_groups(request).await,
            Request::Inbox { .. } | Request::RoomEvents { .. } | Request::Stop | Request::DeviceLink { .. } => {
                Err("handled by the connection".into())
            }
            Request::Conversations => {
                let conversations: Vec<Value> = app
                    .conversations()
                    .await
                    .map_err(text)?
                    .into_iter()
                    .map(|c| {
                        json!({
                            "with": c.person,
                            "count": c.count,
                            "unread": c.unread,
                            "muted": c.muted,
                            "last": c.last.as_ref().map(|e| entry(&c.person, e)),
                        })
                    })
                    .collect();
                Ok(json!({ "conversations": conversations }))
            }
            Request::Messages { person, before, limit } => {
                let found = app.messages(&person, before, limit).await.map_err(text)?;
                Ok(json!({ "messages": found.iter().map(|e| entry(&person, e)).collect::<Vec<_>>() }))
            }
            Request::Read { person, up_to } => {
                let up_to = match up_to {
                    Some(seq) => seq,
                    None => app.messages(&person, None, 1).await.map_err(text)?.first().map(|e| e.seq).ok_or("no messages with them")?,
                };
                app.mark_read(&person, up_to).await;
                Ok(json!({ "read": person, "up_to": up_to }))
            }
            Request::Fetch { person, attachment: id, out } => {
                let attachment = attachment(&id)?;
                let from = burrow::PersonId::from_text(person.trim()).ok_or_else(|| format!("not a person id: {person}"))?;
                node.fetch_attachment_to(from, &attachment, Path::new(&out), None).await.map_err(text)?;
                Ok(json!({ "saved": out, "size": attachment.size }))
            }
            Request::Post { person, text: words } => {
                app.post(&person, words).await.map_err(text)?;
                Ok(json!({ "posted": person }))
            }
            Request::RoomHost { name, secret } => {
                let room = app.host_room(name, room_secret(&secret)).await.map_err(text)?;
                self.listen(room).await;
                Ok(json!({ "hosting": node.id().to_z32() }))
            }
            Request::RoomJoin { host, name, secret } => {
                let room = app.join_room(endpoint(&host)?, name, room_secret(&secret)).await.map_err(text)?;
                let slot = room.slot();
                self.listen(room).await;
                Ok(json!({ "joined": host, "slot": slot }))
            }
            Request::RoomSay { to, text: words } => {
                let room = app.room().await.ok_or("not in a room")?;
                room.send_datagram(to.unwrap_or(EVERYONE), words.as_bytes()).map_err(text)?;
                Ok(json!({ "said": words }))
            }
            Request::RoomMembers => {
                let room = app.room().await.ok_or("not in a room")?;
                let members: Vec<Value> = room
                    .members()
                    .into_iter()
                    .map(|m| json!({ "slot": m.slot, "name": m.name, "person": m.person.to_text(), "host": m.host, "connected": m.connected }))
                    .collect();
                Ok(json!({ "you": room.slot(), "members": members }))
            }
            Request::RoomLeave => {
                if !app.leave_room().await {
                    return Err("not in a room".into());
                }
                Ok(json!({ "left": true }))
            }
            Request::PushSet { urls } => {
                let targets = urls.iter().map(|u| push_target(u)).collect::<Result<Vec<_>, _>>()?;
                node.set_push(targets).await.map_err(text)?;
                Ok(json!({ "push": urls }))
            }
            Request::Storage { cap } => {
                if let Some(cap) = cap {
                    node.set_storage_cap(Some(cap)).await.map_err(text)?;
                }
                let used = node.storage_used().await.map_err(text)?;
                Ok(json!({ "used": used, "cap": node.storage_cap() }))
            }
        }
    }

    pub async fn listen(&self, room: Arc<Room>) {
        let events = self.room_events.clone();
        let task = tokio::spawn(async move {
            while let Some((from, data)) = room.next_datagram().await {
                events.push(json!({ "event": "said", "from": from, "text": String::from_utf8_lossy(&data) }));
            }
        });
        if let Some(old) = self.listening.lock().await.replace(task) {
            old.abort();
        }
    }
}
