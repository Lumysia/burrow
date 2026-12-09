mod access;
pub mod app;
mod attachments;
mod board;
mod circle;
pub mod ffi;
mod gossip;
pub mod groups;
mod identity;
mod items;
mod lan;
mod link;
pub mod lobby;
mod log;
mod mail;
mod mailbox;
mod messages;
mod node;
mod proxy;
mod push;
mod receive;
mod records;
mod room;
mod saved;
mod seeds;
pub mod session;
pub use burrow_suite as suite;

pub use attachments::{Attachment, MAX_ATTACHMENTS, guess_mime};
pub use board::{NOSTR_RELAYS, PKARR_RELAYS, Probe};
pub use circle::{Circle, Friend, InviteState, Mark, OwnProfile, invite_id};
pub use identity::{
    Device, DeviceEntry, DeviceList, DevicePublic, FriendCode, Identity, Invite, PersonId, RecoveryKey, RecoverySecret, Rollover, read_code,
};
pub use items::{Draft, Item, Opened};
pub use link::{Handover, Joined, Joining, Linking, Meeting, Offer};
pub use log::{LOG_BYTES, LOG_FILTER, set_log};
pub use mail::{MAIL_RELAYS, MailAccount, MailKept, MailSecurity, MailServer, MailSettings, MailState, MailStatus};
pub use mailbox::{MailboxLimits, mailbox_link};
pub use messages::{Fields, MAX_ACTIVITY, MAX_FIELDS, MAX_FIELDS_BYTES, MAX_PICTURE, Message, Presence, check_fields, picture_hash};
pub use node::{
    FoundByCode, LETTER_AFTER, MAX_TEXT, MomentNote, Node, NoteWhat, Progress, Relays, Settings, default_boards, default_pkarr_relays,
    default_relays, recovered,
};
pub use proxy::{Proxy, Route};
pub use push::{MAX_TARGETS, PushTarget};
pub use records::{LETTERS, Letter, MAX_LETTER, PERIOD, RecordKey, Records, letter_item};
pub use room::{EVERYONE, HOST, KEEP_PLACE, MAX_DATAGRAM, MAX_SAY, Member, Room, RoomEvent, RoomPath};
pub use saved::Saved;
pub use seeds::SeedPolicy;

uniffi::setup_scaffolding!();

pub(crate) fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |t| t.as_secs())
}

pub(crate) fn web_tls() -> Option<rustls::ClientConfig> {
    let roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
    let provider = std::sync::Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    Some(
        rustls::ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .ok()?
            .with_root_certificates(roots)
            .with_no_client_auth(),
    )
}

pub(crate) fn strict<T: serde::de::DeserializeOwned>(bytes: &[u8]) -> Option<T> {
    let (value, rest) = postcard::take_from_bytes(bytes).ok()?;
    rest.is_empty().then_some(value)
}

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("not a relay address: {0}")]
    Relay(String),
    #[error("not a proxy this device can use (http, socks5 or socks5h): {0}")]
    Proxy(String),
    #[error("could not seal a record")]
    Seal,
    #[error("could not publish a record: {0}")]
    Publish(String),
    #[error("the handshake failed: {0}")]
    Handshake(String),
    #[error("{0}")]
    Stream(String),
    #[error("{0}")]
    Network(String),
    #[error("{0}")]
    Refused(String),
    #[error("{}", outdated(*.0))]
    Outdated(crate::session::Compat),
    #[error("{0}")]
    Storage(String),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Bind(#[from] iroh::endpoint::BindError),
    #[error(transparent)]
    Connect(#[from] iroh::endpoint::ConnectError),
    #[error(transparent)]
    ConnectWithOpts(#[from] iroh::endpoint::ConnectWithOptsError),
    #[error(transparent)]
    Connecting(#[from] iroh::endpoint::ConnectingError),
    #[error(transparent)]
    Connection(#[from] iroh::endpoint::ConnectionError),
}

fn outdated(compat: crate::session::Compat) -> &'static str {
    match compat {
        crate::session::Compat::WeNeedUpdate => "this app is older than the other side's; update it",
        _ => "the other side's app is older than this one; it needs an update",
    }
}
