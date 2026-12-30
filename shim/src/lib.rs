mod board;
mod byte_string;
mod connection;
pub mod endpoint;
mod frames;
mod mail;
pub mod proxy;
mod reading;
mod relay_line;

pub use connection::{Connection, LoadInfo, MessageStream, PathInfo};
pub use endpoint::{Congestion, Endpoint, EndpointAddress, EndpointConfig, HomeRelay, NetReport, Relay, default_relays, probe_relay};
pub use board::{Dht, Found, Nostr, NostrEvent, NostrFilter, NostrTagFilter, Pkarr, ed25519_public_key, nostr_public_key};
pub use mail::{FetchedMail, MailAccount, MailPage, MailSecurity, MailServer, Inbox, Mailbox, create_chatmail_account, mail_limit, open_mail, seal_mail};
pub use proxy::ProxyBridge;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum ShimError {
    #[error("invalid: {reason}")]
    Invalid { reason: String },
    #[error("unreachable: {reason}")]
    Unreachable { reason: String },
    #[error("closed: {reason}")]
    Closed { reason: String },
    #[error("too large, limit {limit}")]
    TooLarge { limit: u64 },
    #[error("failed: {reason}")]
    Failed { reason: String },
}

impl ShimError {
    pub fn invalid(reason: impl std::fmt::Display) -> Self {
        Self::Invalid { reason: reason.to_string() }
    }

    pub fn unreachable(reason: impl std::fmt::Display) -> Self {
        Self::Unreachable { reason: reason.to_string() }
    }

    pub fn closed(reason: impl std::fmt::Display) -> Self {
        Self::Closed { reason: reason.to_string() }
    }

    pub fn failed(reason: impl std::fmt::Display) -> Self {
        Self::Failed { reason: reason.to_string() }
    }
}
