use crate::{Options, wire::Request};

fn number<T: std::str::FromStr>(o: &Options, flag: &str, what: &str) -> Result<Option<T>, String> {
    o.value(flag).map(|v| v.parse().map_err(|_| format!("{flag} takes {what}"))).transpose()
}

fn none_or(text: String) -> Option<String> {
    (text != "none").then_some(text)
}

pub fn request(command: &str, options: &Options) -> Result<Request, String> {
    let o = options;
    Ok(match command {
        "devices" => Request::Devices,
        "diagnose" => Request::Diagnose,
        "device" => match o.word(0, "device command (link, remove, rename, color)")?.as_str() {
            "link" => Request::DeviceLink {
                target: o.word(1, "code or link")?,
                label: o.value("--label").unwrap_or_else(|| "New device".into()),
                keeper: o.has("--keeper"),
                color: o.value("--color"),
            },
            "color" => Request::DeviceColor { endpoint: o.word(1, "device")?, color: none_or(o.word(2, "color (or none)")?) },
            "remove" => Request::DeviceRemove { endpoint: o.word(1, "device")? },
            "rename" => Request::DeviceRename { endpoint: o.word(1, "device")?, label: o.rest(2, "label")? },
            other => return Err(format!("unknown device command {other}")),
        },
        "invite" => Request::Invite {
            uses: o.value("--uses").map(|u| u.parse().map_err(|_| "--uses takes a number")).transpose()?,
            days: o.value("--days").map(|d| d.parse().map_err(|_| "--days takes a number of days")).transpose()?,
        },
        "invites" => Request::Invites,
        "revoke" => Request::Revoke { id: o.word(0, "invite id")? },
        "block" => Request::Block { person: o.word(0, "person")? },
        "unblock" => Request::Unblock { person: o.word(0, "person")? },
        "mute" => Request::Mute { person: o.word(0, "person")?, muted: true },
        "unmute" => Request::Mute { person: o.word(0, "person")?, muted: false },
        "blocked" => Request::Blocked,
        "request" => Request::Ask { invite: o.word(0, "invite link")? },
        "profile" => Request::Profile { name: o.value("--name"), field: o.value("--field"), picture: o.value("--picture") },
        "picture" => Request::Picture { hash: o.word(0, "picture")?, out: o.word(1, "file to write")? },
        "presence" => Request::Presence {
            what: o.words.get(0..).map(|w| w.join(" ")).filter(|w| !w.is_empty()),
            room: o.value("--room"),
            friends: o.value("--friends"),
        },
        "name" => Request::Name { person: o.word(0, "person")?, name: o.rest(1, "name")? },
        "requests" => Request::Requests,
        "accept" => Request::Accept { person: o.word(0, "person")? },
        "decline" => Request::Decline { person: o.word(0, "person")? },
        "remove" => Request::Remove { person: o.word(0, "person")? },
        "friends" => Request::Friends,
        "send" => Request::Send {
            person: o.word(0, "person")?,
            text: if o.has("--attach") { o.words.get(1..).map(|w| w.join(" ")).unwrap_or_default() } else { o.rest(1, "text")? },
            reply: o.value("--reply"),
            attach: o.values("--attach"),
        },
        "inbox" => Request::Inbox { follow: o.has("--follow") },
        "conversations" => Request::Conversations,
        "messages" => Request::Messages {
            person: o.word(0, "person")?,
            before: o.value("--before").map(|b| b.parse().map_err(|_| "--before takes a message number")).transpose()?,
            limit: o.value("--limit").map(|l| l.parse().map_err(|_| "--limit takes a number")).transpose()?.unwrap_or(50),
        },
        "read" => Request::Read {
            person: o.word(0, "person")?,
            up_to: o.value("--up-to").map(|u| u.parse().map_err(|_| "--up-to takes a message number")).transpose()?,
        },
        "fetch" => {
            Request::Fetch { person: o.word(0, "person")?, attachment: o.word(1, "attachment id")?, out: o.word(2, "file to write")? }
        }
        "forget" => Request::Forget { person: o.word(0, "person")? },
        "edit" => {
            Request::Edit { person: o.word(0, "person or group conversation")?, id: o.word(1, "message id")?, text: o.rest(2, "text")? }
        }
        "unsend" => Request::Unsend { person: o.word(0, "person or group conversation")?, id: o.word(1, "message id")? },
        "delete" => Request::DeleteForMe {
            person: o.word(0, "person or group conversation")?,
            ids: o.words.get(1..).filter(|w| !w.is_empty()).ok_or("which message ids?")?.to_vec(),
        },
        "receipts" => Request::Receipts {
            on: match o.words.first().map(String::as_str) {
                None => None,
                Some("on") => Some(true),
                Some("off") => Some(false),
                Some(other) => return Err(format!("receipts takes on or off, not {other}")),
            },
        },
        "clear" => Request::Clear { person: o.word(0, "person or group conversation")? },
        "post" => Request::Post { person: o.word(0, "person")?, text: o.rest(1, "text")? },
        "room" => match o.word(0, "room command (host, join, say, send, members, paths, kick, ignore, events, leave)")?.as_str() {
            "host" => Request::RoomHost {
                name: o.value("--name").unwrap_or_else(|| "Host".into()),
                secret: o.value("--secret").ok_or("--secret")?,
            },
            "join" => Request::RoomJoin {
                host: o.word(1, "host device")?,
                name: o.value("--name").unwrap_or_else(|| "Guest".into()),
                secret: o.value("--secret").ok_or("--secret")?,
            },
            "say" => Request::RoomSay { text: o.rest(1, "text")? },
            "send" => Request::RoomSend { to: number(o, "--to", "a slot number")?, text: o.rest(1, "text")? },
            "members" => Request::RoomMembers,
            "paths" => Request::RoomPaths,
            "kick" => Request::RoomKick { slot: o.word(1, "slot")?.parse().map_err(|_| "a slot is a number")? },
            "ignore" | "unignore" => {
                Request::RoomIgnore { slot: o.word(1, "slot")?.parse().map_err(|_| "a slot is a number")?, ignored: o.words[0] == "ignore" }
            }
            "events" => Request::RoomEvents { follow: o.has("--follow") },
            "leave" => Request::RoomLeave,
            other => return Err(format!("unknown room command {other}")),
        },
        "lobby" => match o.word(0, "lobby command (list, host, join)")?.as_str() {
            "list" => Request::LobbyList { topic: o.word(1, "topic")? },
            "host" => Request::LobbyHost {
                topic: o.word(1, "topic")?,
                places: number(o, "--places", "a number from 2 to 64")?.unwrap_or(8),
                payload: o.value("--payload").unwrap_or_default(),
                name: o.value("--name").unwrap_or_else(|| "Host".into()),
            },
            "join" => Request::LobbyJoin {
                topic: o.word(1, "topic")?,
                listing: o.word(2, "listing")?,
                name: o.value("--name").unwrap_or_else(|| "Guest".into()),
            },
            other => return Err(format!("unknown lobby command {other}")),
        },
        "groups" => Request::Groups,
        "group" => match o.word(0, "group command (create, members, add, remove, role, leave, rename, say)")?.as_str() {
            "create" => Request::GroupCreate {
                name: o.value("--name").ok_or("--name: the group's name")?,
                members: o.words.get(1..).map(<[String]>::to_vec).unwrap_or_default(),
            },
            "members" => Request::GroupMembers { group: o.word(1, "group")? },
            "add" => Request::GroupAdd {
                group: o.word(1, "group")?,
                person: o.word(2, "person")?,
                role: o.value("--role").unwrap_or_else(|| "member".into()),
            },
            "remove" => Request::GroupRemove { group: o.word(1, "group")?, person: o.word(2, "person")? },
            "role" => Request::GroupRole { group: o.word(1, "group")?, person: o.word(2, "person")?, role: o.word(3, "role")? },
            "leave" => Request::GroupLeave { group: o.word(1, "group")? },
            "rename" => Request::GroupRename { group: o.word(1, "group")?, name: o.rest(2, "name")? },
            "say" => Request::GroupSay {
                group: o.word(1, "group")?,
                text: if o.has("--attach") { o.words.get(2..).map(|w| w.join(" ")).unwrap_or_default() } else { o.rest(2, "text")? },
                reply: o.value("--reply"),
                attach: o.values("--attach"),
            },
            other => return Err(format!("unknown group command {other}")),
        },
        "moments" => Request::Moments {
            before: o.value("--before").map(|b| b.parse().map_err(|_| "--before takes a time")).transpose()?,
            limit: o.value("--limit").map(|l| l.parse().map_err(|_| "--limit takes a number")).transpose()?.unwrap_or(20),
        },
        "moment" => match o.word(0, "moment command (post, comment, like, unlike, delete)")?.as_str() {
            "post" => Request::MomentPost {
                text: if o.has("--attach") { o.words.get(1..).map(|w| w.join(" ")).unwrap_or_default() } else { o.rest(1, "text")? },
                attach: o.values("--attach"),
                group: o.value("--group"),
                to: o.values("--to"),
            },
            "comment" => Request::MomentComment { moment: o.word(1, "moment")?, text: o.rest(2, "text")? },
            "like" => Request::MomentLike { moment: o.word(1, "moment")?, liked: true },
            "unlike" => Request::MomentLike { moment: o.word(1, "moment")?, liked: false },
            "delete" => Request::MomentDelete { moment: o.word(1, "moment")? },
            other => return Err(format!("unknown moment command {other}")),
        },
        "push" => match o.word(0, "push command (set)")?.as_str() {
            "set" => Request::PushSet { urls: o.words[1..].to_vec() },
            other => return Err(format!("unknown push command {other}")),
        },
        "mail" => match o.words.first().map(String::as_str) {
            None => Request::Mail { on: None, relays: None },
            Some("on") => Request::Mail { on: Some(true), relays: None },
            Some("off") => Request::Mail { on: Some(false), relays: None },
            Some("relays") => Request::Mail { on: None, relays: Some(o.words[1..].to_vec()) },
            Some(other) => return Err(format!("unknown mail command {other}")),
        },
        "storage" => {
            Request::Storage { cap: o.value("--cap").map(|c| c.parse().map_err(|_| "--cap takes a number of bytes")).transpose()? }
        }
        "seeding" => {
            Request::Seeding { per_friend: number(o, "--per-friend", "a number of bytes")?, days: number(o, "--days", "a number of days")? }
        }
        "stop" => Request::Stop,
        other => return Err(format!("unknown command {other}; `burrow help` lists them")),
    })
}
