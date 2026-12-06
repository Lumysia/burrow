//! A friends circle with no servers: a key pair as the player, connections by key over iroh, and records on the
//! Mainline DHT. The plan is in docs/design.md.

mod ffi;
mod identity;
mod mailbox;
mod messages;
mod node;
mod records;
mod relay;
pub mod session;
pub mod suite;

pub use identity::{Device, DeviceEntry, DeviceList, DevicePublic, Identity, PersonId, Rollover, invite, read_invite};
pub use mailbox::{Letter, SLOTS};
pub use messages::{Avatar, MAX_PICTURE, Message, Presence, picture_hash};
pub use node::{Node, Relays, Settings};
pub use records::{RecordKey, Records};
pub use relay::{KEEP_PLACE, Member, Room, lan_address};

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("not a relay address: {0}")]
    Relay(String),
    #[error("could not seal a record")]
    Seal,
    #[error("could not publish a record: {0}")]
    Publish(String),
    #[error("the handshake failed: {0}")]
    Handshake(String),
    #[error("a message did not go through: {0}")]
    Stream(String),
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
