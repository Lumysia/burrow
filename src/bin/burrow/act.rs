use std::{path::Path, sync::Arc};

use burrow::{Attachment, EVERYONE, Identity, Invite, Node, PersonId, PushTarget, RecordKey, Room, RoomEvent};
use iroh::EndpointId;
use serde_json::{Value, json};
use tokio::sync::Mutex;

use crate::{Folder, inbox::Inbox, wire::Request};

pub struct Daemon {
    pub node: Arc<Node>,
    pub folder: crate::folder::Folder,
    pub identity: std::sync::Mutex<Option<Identity>>,
    pub inbox: Arc<Inbox>,
    pub room: Mutex<Option<Arc<Room>>>,
    pub room_events: Arc<Inbox>,
}

fn person(text: &str) -> Result<PersonId, String> {
    PersonId::from_text(text.trim()).ok_or_else(|| format!("not a person id: {text}"))
}

fn endpoint(text: &str) -> Result<EndpointId, String> {
    let text = text.trim();
    EndpointId::from_z32(text).or_else(|_| text.parse::<EndpointId>()).map_err(|_| format!("not a device id: {text}"))
}

fn id16(text: &str) -> Result<[u8; 16], String> {
    let bytes = data_encoding::HEXLOWER_PERMISSIVE.decode(text.trim().as_bytes()).map_err(|_| format!("not a message id: {text}"))?;
    bytes.try_into().map_err(|_| format!("not a message id: {text}"))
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

fn keeper(daemon: &Daemon) -> Result<Identity, String> {
    if daemon.node.removed() {
        return Err("this device was removed from its person's device list".into());
    }
    if !daemon.node.is_keeper() {
        return Err("only the keeper device can change the device list; the list names another device as keeper".into());
    }
    let identity = daemon.identity.lock().expect("identity").as_ref().map(|i| Identity::from_root(i.root()));
    identity.ok_or_else(|| "only the keeper device can change the device list; this folder has no root".to_string())
}

fn room_event(event: &RoomEvent) -> Value {
    match event {
        RoomEvent::Joined { slot, name } => json!({ "event": "joined", "slot": slot, "name": name }),
        RoomEvent::Back { slot, name } => json!({ "event": "back", "slot": slot, "name": name }),
        RoomEvent::Away { slot, name } => json!({ "event": "away", "slot": slot, "name": name }),
        RoomEvent::Left { slot, name } => json!({ "event": "left", "slot": slot, "name": name }),
        RoomEvent::Path { slot, relayed } => json!({ "event": "path", "slot": slot, "relayed": relayed }),
        RoomEvent::Reconnecting { reason } => json!({ "event": "reconnecting", "reason": reason }),
        RoomEvent::Reconnected { after } => json!({ "event": "reconnected", "after_ms": after.as_millis() }),
        RoomEvent::Ended { reason } => json!({ "event": "ended", "reason": reason }),
    }
}

fn room_secret(secret: &str) -> [u8; 32] {
    RecordKey::room("burrow cli room", secret).secret()
}

impl Daemon {
    pub async fn act(&self, request: Request) -> Result<Value, String> {
        let node = &self.node;
        match request {
            Request::Status => {
                let list = node.own_list().ok_or("not linked")?;
                let address = data_encoding::BASE32_NOPAD.encode(&postcard::to_stdvec(&node.addr()).expect("encodes")).to_lowercase();
                Ok(json!({
                    "person": list.person().to_text(),
                    "device": node.id().to_z32(),
                    "keeper": node.is_keeper(),
                    "holds_root": self.identity.lock().expect("identity").is_some(),
                    "removed": node.removed(),
                    "address": address,
                    "friends": node.circle().friends().count(),
                    "storage_used": node.storage_used().await.map_err(|e| e.to_string())?,
                }))
            }
            Request::Devices => {
                let list = node.own_list().ok_or("not linked")?;
                let devices: Vec<Value> = list
                    .devices()
                    .iter()
                    .map(|e| json!({ "device": e.device.endpoint.to_z32(), "label": e.label, "this": e.device.endpoint == node.id() }))
                    .collect();
                Ok(json!({ "version": list.version(), "devices": devices }))
            }
            Request::DeviceLink { target, label, keeper: hand_over } => {
                let identity = keeper(self)?;
                let linking = node.link_device(&target).await.map_err(|e| e.to_string())?;
                let list = linking.confirm(node, &identity, label, hand_over).await.map_err(|e| e.to_string())?;
                if hand_over {
                    self.folder.forget_identity()?;
                    *self.identity.lock().expect("identity") = None;
                }
                Ok(json!({ "words": linking.words, "version": list.version(), "keeper_moved": hand_over }))
            }
            Request::DeviceRemove { endpoint: text } => {
                let identity = keeper(self)?;
                let target = endpoint(&text)?;
                let list = node.own_list().ok_or("not linked")?;
                if list.find(&target).is_none() {
                    return Err(format!("{text} is not one of this person's devices"));
                }
                if target == node.id() {
                    return Err("this is the keeper; hand the keeper role to another device first (device link --keeper)".into());
                }
                node.set_list(list.changed(&identity, |d| d.retain(|e| e.device.endpoint != target))).await.map_err(|e| e.to_string())?;
                Ok(json!({ "removed": text }))
            }
            Request::DeviceRename { endpoint: text, label } => {
                let identity = keeper(self)?;
                let target = endpoint(&text)?;
                let list = node.own_list().ok_or("not linked")?;
                if list.find(&target).is_none() {
                    return Err(format!("{text} is not one of this person's devices"));
                }
                let renamed =
                    list.changed(&identity, |d| d.iter_mut().filter(|e| e.device.endpoint == target).for_each(|e| e.label = label.clone()));
                node.set_list(renamed).await.map_err(|e| e.to_string())?;
                Ok(json!({ "renamed": text, "label": label }))
            }
            Request::Invite => Ok(json!({ "invite": node.invite().ok_or("not linked")?.link("burrow") })),
            Request::Ask { invite, name } => {
                let invite = Invite::read(&invite).ok_or("not an invite link")?;
                node.request(&invite, name).await.map_err(|e| e.to_string())?;
                Ok(json!({ "asked": invite.person.to_text() }))
            }
            Request::Requests => {
                let open: Vec<Value> =
                    node.circle().requests().into_iter().map(|(person, name)| json!({ "from": person.to_text(), "name": name })).collect();
                Ok(json!({ "requests": open }))
            }
            Request::Accept { person: who, name } => {
                node.accept(person(&who)?, name).await.map_err(|e| e.to_string())?;
                Ok(json!({ "accepted": who }))
            }
            Request::Decline { person: who } => {
                node.decline(person(&who)?).await.map_err(|e| e.to_string())?;
                Ok(json!({ "declined": who }))
            }
            Request::Remove { person: who } => {
                node.remove(person(&who)?).await.map_err(|e| e.to_string())?;
                Ok(json!({ "removed": who }))
            }
            Request::Friends => {
                let friends: Vec<Value> = node
                    .circle()
                    .friends()
                    .map(|(p, f)| {
                        json!({
                            "person": p.to_text(),
                            "name": f.name,
                            "devices": f.list.devices().iter().map(|e| e.device.endpoint.to_z32()).collect::<Vec<_>>(),
                            "keys_ready": node.pair_with(p).is_some(),
                        })
                    })
                    .collect();
                Ok(json!({ "friends": friends }))
            }
            Request::Send { person: who, text, reply, attach } => {
                let mut attachments = Vec::new();
                if text.is_empty() && attach.is_empty() {
                    return Err("which text? (or --attach a file)".into());
                }
                for path in attach {
                    let path = Path::new(&path);
                    if path.is_dir() {
                        return Err(format!("{} is a directory; attach files", path.display()));
                    }
                    if !path.is_file() {
                        return Err(format!("{}: no such file", path.display()));
                    }
                    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                    attachments
                        .push(node.attach_file(path, name, "application/octet-stream".into(), None).await.map_err(|e| e.to_string())?);
                }
                let reply = reply.as_deref().map(id16).transpose()?;
                let id = node.send_direct(person(&who)?, &text, reply, attachments).await.map_err(|e| e.to_string())?;
                Ok(json!({ "id": data_encoding::HEXLOWER.encode(&id) }))
            }
            Request::Inbox { .. } | Request::RoomEvents { .. } | Request::Stop => Err("handled by the connection".into()),
            Request::Confirm { ids } => {
                let ids: Vec<Vec<u8>> = ids.iter().map(|id| id16(id).map(|b| b.to_vec())).collect::<Result<_, _>>()?;
                node.confirm(&ids).await;
                Ok(json!({ "confirmed": ids.len() }))
            }
            Request::Fetch { person: who, attachment: text, out } => {
                let attachment = attachment(&text)?;
                node.fetch_attachment_to(person(&who)?, &attachment, Path::new(&out), None).await.map_err(|e| e.to_string())?;
                Ok(json!({ "saved": out, "size": attachment.size }))
            }
            Request::Post { person: who, text } => {
                node.post(person(&who)?, text.as_bytes()).await.map_err(|e| e.to_string())?;
                Ok(json!({ "posted": who }))
            }
            Request::RoomHost { name, secret } => {
                self.leave_room().await;
                let secret = room_secret(&secret);
                let room = Room::host(node.clone(), name.clone(), secret).await.map_err(|e| e.to_string())?;
                self.folder.keep_room(&name, &secret, &room.members());
                self.watch_room(room.clone(), Some((name, secret)));
                *self.room.lock().await = Some(room);
                Ok(json!({ "hosting": node.id().to_z32() }))
            }
            Request::RoomJoin { host, name, secret } => {
                self.leave_room().await;
                let room = Room::join(node.clone(), endpoint(&host)?, name, room_secret(&secret)).await.map_err(|e| e.to_string())?;
                self.watch_room(room.clone(), None);
                let slot = room.slot();
                *self.room.lock().await = Some(room);
                Ok(json!({ "joined": host, "slot": slot }))
            }
            Request::RoomSay { to, text } => {
                let room = self.room.lock().await.clone().ok_or("not in a room")?;
                room.send_datagram(to.unwrap_or(EVERYONE), text.as_bytes()).map_err(|e| e.to_string())?;
                Ok(json!({ "said": text }))
            }
            Request::RoomMembers => {
                let room = self.room.lock().await.clone().ok_or("not in a room")?;
                let members: Vec<Value> = room
                    .members()
                    .into_iter()
                    .map(|m| json!({ "slot": m.slot, "name": m.name, "person": m.person.to_text(), "host": m.host, "connected": m.connected }))
                    .collect();
                Ok(json!({ "you": room.slot(), "members": members }))
            }
            Request::RoomLeave => {
                if !self.leave_room().await {
                    return Err("not in a room".into());
                }
                Ok(json!({ "left": true }))
            }
            Request::PushSet { urls } => {
                let targets = urls.iter().map(|u| push_target(u)).collect::<Result<Vec<_>, _>>()?;
                node.set_push(targets).await.map_err(|e| e.to_string())?;
                Ok(json!({ "push": urls }))
            }
            Request::Storage { cap } => {
                if let Some(cap) = cap {
                    node.set_storage_cap(Some(cap)).await.map_err(|e| e.to_string())?;
                }
                let used = node.storage_used().await.map_err(|e| e.to_string())?;
                Ok(json!({ "used": used, "cap": node.storage_cap() }))
            }
        }
    }

    pub async fn leave_room(&self) -> bool {
        let Some(room) = self.room.lock().await.take() else { return false };
        room.close();
        self.folder.forget_room();
        true
    }

    pub async fn host_again(&self) {
        let Some((name, secret, members)) = self.folder.hosted_room() else { return };
        match Room::host_again(self.node.clone(), name.clone(), secret, members).await {
            Ok(room) => {
                self.watch_room(room.clone(), Some((name, secret)));
                *self.room.lock().await = Some(room);
            }
            Err(error) => eprintln!("could not host the room again: {error}"),
        }
    }

    fn watch_room(&self, room: Arc<Room>, hosted: Option<(String, [u8; 32])>) {
        let events = self.room_events.clone();
        let heard = room.clone();
        tokio::spawn(async move {
            while let Some((from, data)) = heard.next_datagram().await {
                events.push(json!({ "event": "said", "from": from, "text": String::from_utf8_lossy(&data) })).await;
            }
        });
        let (events, folder) = (self.room_events.clone(), Folder(self.folder.path().to_path_buf()));
        tokio::spawn(async move {
            while let Some(event) = room.next_event().await {
                events.push(room_event(&event)).await;
                if let Some((name, secret)) = &hosted {
                    folder.keep_room(name, secret, &room.members());
                }
            }
        });
    }
}
