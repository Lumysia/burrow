use std::{path::Path, sync::Arc};

use burrow::{
    Attachment, Presence, PushTarget,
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
    pub public: Mutex<Option<Arc<burrow::Room>>>,
    pub lobbies: crate::rooms::Lobbies,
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

pub fn endpoint(text: &str) -> Result<iroh::EndpointId, String> {
    let text = text.trim();
    iroh::EndpointId::from_z32(text).or_else(|_| text.parse::<iroh::EndpointId>()).map_err(|_| format!("not a device id: {text}"))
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

fn message_bytes(text: &str) -> Result<Vec<u8>, String> {
    data_encoding::HEXLOWER_PERMISSIVE.decode(text.trim().as_bytes()).map_err(|_| format!("not a message id: {text}"))
}

fn presence(presence: &Presence) -> Value {
    match presence {
        Presence::Offline => json!("offline"),
        Presence::Online => json!("online"),
        Presence::Active { activity, room } => json!({ "doing": String::from_utf8_lossy(activity), "room": room }),
    }
}

fn chosen(what: &str, room: Option<String>) -> Result<Presence, String> {
    Ok(match what.trim() {
        "" => return Err("which presence? online, offline or what you are doing".into()),
        "online" => Presence::Online,
        "offline" => Presence::Offline,
        doing => Presence::Active { activity: doing.as_bytes().to_vec(), room },
    })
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
        color: Option<String>,
        to: tokio::sync::mpsc::UnboundedSender<Vec<String>>,
    ) -> Result<Value, String> {
        let shown = Arc::new(Shown { words: std::sync::Mutex::default(), to });
        let list = self.app.add_device(&target, label, color, keeper, shown.clone()).await.map_err(text)?;
        let words = shown.words.lock().expect("words").clone();
        Ok(json!({ "words": words, "version": list.version(), "keeper_moved": keeper }))
    }

    pub async fn act(&self, request: Request) -> Result<Value, String> {
        let app = &self.app;
        let node = app.network();
        match request {
            Request::Diagnose => {
                let found = node.diagnose().await;
                let probes = |probes: &[burrow::Probe]| {
                    probes
                        .iter()
                        .map(|p| json!({ "target": p.target, "reached": p.reached, "ms": p.ms, "note": p.note }))
                        .collect::<Vec<_>>()
                };
                let devices: Vec<Value> = found
                    .devices
                    .iter()
                    .map(|d| json!({ "person": d.person, "device": d.device, "connected": d.connected, "relay": d.relay, "rtt_ms": d.rtt_ms }))
                    .collect();
                Ok(json!({
                    "home_relays": probes(&found.home_relays),
                    "relays": probes(&found.relays),
                    "boards": probes(&found.boards),
                    "addresses": found.addresses,
                    "mail": probes(&found.mail),
                    "devices": devices,
                }))
            }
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
                    .map(|d| {
                        json!({
                            "device": d.device,
                            "label": d.label,
                            "color": d.color,
                            "this": d.this,
                            "keeper": d.keeper,
                            "online": d.presence != Presence::Offline,
                            "presence": presence(&d.presence),
                            "last_seen": d.last_seen,
                        })
                    })
                    .collect();
                Ok(json!({ "version": version, "devices": devices }))
            }
            Request::DeviceRemove { endpoint } => {
                app.remove_device(&endpoint).await.map_err(text)?;
                Ok(json!({ "removed": endpoint }))
            }
            Request::DeviceColor { endpoint, color } => {
                app.set_device_color(&endpoint, color.clone()).map_err(text)?;
                Ok(json!({ "device": endpoint, "color": color }))
            }
            Request::Presence { what, room, friends } => {
                if let Some(what) = what {
                    let mine = chosen(&what, room)?;
                    let theirs = friends.map(|f| chosen(&f, None)).transpose()?;
                    app.set_presence(mine, theirs).map_err(text)?;
                }
                let shown = app.devices().into_iter().find(|d| d.this).map(|d| presence(&d.presence));
                Ok(json!({ "presence": shown }))
            }
            Request::Picture { hash, out } => {
                let hash = data_encoding::HEXLOWER_PERMISSIVE.decode(hash.trim().as_bytes()).map_err(|_| "not a picture hash")?;
                let bytes = app.picture(&hash).await.map_err(text)?.ok_or("no such picture here yet")?;
                std::fs::write(&out, &bytes).map_err(text)?;
                Ok(json!({ "saved": out, "size": bytes.len() }))
            }
            Request::Edit { person, id, text: words } => {
                let edited = app.edit_message(&person, &message_bytes(&id)?, words).await.map_err(text)?;
                Ok(crate::inbox::entry(&person, &edited))
            }
            Request::Unsend { person, id } => {
                app.delete_for_everyone(&person, &message_bytes(&id)?).await.map_err(text)?;
                Ok(json!({ "deleted": id, "for": "everyone" }))
            }
            Request::DeleteForMe { person, ids } => {
                let bytes = ids.iter().map(|id| message_bytes(id)).collect::<Result<Vec<_>, _>>()?;
                app.delete_for_me(&person, bytes).await.map_err(text)?;
                Ok(json!({ "deleted": ids, "for": "me" }))
            }
            Request::Receipts { on } => {
                if let Some(on) = on {
                    app.set_read_receipts(on).await.map_err(text)?;
                }
                Ok(json!({ "read_receipts": app.read_receipts().await }))
            }
            Request::Clear { person } => {
                app.clear_conversation(&person).await.map_err(text)?;
                Ok(json!({ "cleared": person }))
            }
            Request::Forget { person } => {
                app.forget_conversation(&person).await.map_err(text)?;
                Ok(json!({ "forgot": person }))
            }
            Request::Seeding { per_friend, days } => {
                let mut policy = node.seeding();
                policy.per_friend = per_friend.unwrap_or(policy.per_friend);
                policy.life = days.map_or(policy.life, |d| d * burrow::PERIOD);
                node.set_seeding(policy);
                Ok(json!({ "per_friend": policy.per_friend, "days": policy.life / burrow::PERIOD }))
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
            Request::Profile { name, field, picture } => self.profile(name, field, picture).await,
            Request::Name { person, name } => {
                app.rename_friend(&person, name.clone()).map_err(text)?;
                Ok(json!({ "person": person, "name": name }))
            }
            Request::Requests => {
                let open: Vec<Value> = app.requests().into_iter().map(|r| json!({ "from": r.person, "name": r.name })).collect();
                let sent: Vec<Value> = app.sent_requests().into_iter().map(|r| json!({ "to": r.person, "sent": r.sent })).collect();
                Ok(json!({ "requests": open, "sent": sent }))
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
                            "online": f.presence != Presence::Offline,
                            "presence": presence(&f.presence),
                            "last_seen": f.last_seen,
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
            Request::RoomHost { .. }
            | Request::RoomJoin { .. }
            | Request::RoomSay { .. }
            | Request::RoomSend { .. }
            | Request::RoomMembers
            | Request::RoomPaths
            | Request::RoomKick { .. }
            | Request::RoomIgnore { .. }
            | Request::RoomLeave
            | Request::LobbyList { .. }
            | Request::LobbyHost { .. }
            | Request::LobbyJoin { .. } => self.act_rooms(request).await,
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
                            "read_by": c.read_by.iter().map(|r| json!({ "person": r.person, "up_to": r.up_to })).collect::<Vec<_>>(),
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
            Request::PushSet { urls } => {
                let targets = urls.iter().map(|u| push_target(u)).collect::<Result<Vec<_>, _>>()?;
                node.set_push(targets).await.map_err(text)?;
                Ok(json!({ "push": urls }))
            }
            Request::Mail { on, relays } => {
                if on.is_some() || relays.is_some() {
                    let mut settings = node.mail_settings();
                    settings.on = on.unwrap_or(settings.on);
                    settings.relays = relays.unwrap_or(settings.relays);
                    node.set_mail(settings).await.map_err(text)?;
                }
                let (settings, status) = (node.mail_settings(), node.mail_status());
                Ok(json!({
                    "on": settings.on,
                    "relays": settings.relays,
                    "account": settings.account.map(|a| a.address),
                    "state": format!("{:?}", status.state).to_lowercase(),
                    "address": status.address,
                    "note": status.note,
                    "received": status.received,
                    "sent": status.sent,
                }))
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

    async fn profile(&self, name: Option<String>, field: Option<String>, picture: Option<String>) -> Result<Value, String> {
        let app = &self.app;
        let own = app.own_profile();
        if name.is_some() || field.is_some() {
            let name = name.or_else(|| own.as_ref().map(|p| p.name.clone())).ok_or("--name: the name friends see")?;
            let mut fields = own.as_ref().map(|p| p.fields.clone()).unwrap_or_default();
            if let Some(field) = field {
                let (key, value) = field.split_once('=').ok_or("--field <app.key>=<value>")?;
                if value.is_empty() {
                    fields.remove(key);
                } else {
                    fields.insert(key.into(), value.into());
                }
            }
            app.set_profile(name, fields).await.map_err(text)?;
        }
        if let Some(path) = picture {
            let bytes = if path == "none" { None } else { Some(std::fs::read(&path).map_err(|e| format!("{path}: {e}"))?) };
            app.set_picture(bytes).await.map_err(text)?;
        }
        let profile = app.own_profile();
        let picture = profile.as_ref().and_then(|p| p.picture.as_ref()).map(|hash| data_encoding::HEXLOWER.encode(hash));
        Ok(json!({ "name": profile.as_ref().map(|p| p.name.clone()), "picture": picture, "fields": profile.map(|p| p.fields) }))
    }
}
