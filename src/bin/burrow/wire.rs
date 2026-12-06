use serde::{Deserialize, Serialize};

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "do", rename_all = "kebab-case")]
pub enum Request {
    Status,
    Devices,
    DeviceLink { target: String, label: String, keeper: bool },
    DeviceRemove { endpoint: String },
    DeviceRename { endpoint: String, label: String },
    Invite { uses: Option<u32>, days: Option<u32> },
    Invites,
    Revoke { id: String },
    Block { person: String },
    Unblock { person: String },
    Mute { person: String, muted: bool },
    Blocked,
    Ask { invite: String, name: String },
    Requests,
    Accept { person: String, name: String },
    Decline { person: String },
    Remove { person: String },
    Friends,
    Send { person: String, text: String, reply: Option<String>, attach: Vec<String> },
    Inbox { follow: bool },
    Conversations,
    Messages { person: String, before: Option<u64>, limit: u32 },
    Read { person: String, up_to: Option<u64> },
    Fetch { person: String, attachment: String, out: String },
    Post { person: String, text: String },
    RoomHost { name: String, secret: String },
    RoomJoin { host: String, name: String, secret: String },
    RoomSay { to: Option<u16>, text: String },
    RoomMembers,
    RoomEvents { follow: bool },
    RoomLeave,
    PushSet { urls: Vec<String> },
    Storage { cap: Option<u64> },
    Stop,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "kebab-case")]
pub enum Reply {
    Line { text: String },
    Value { value: serde_json::Value },
    Error { error: String },
    Done,
}
