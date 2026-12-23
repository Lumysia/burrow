mod board;
mod byte_string;
mod connection;
mod endpoint;
mod mail;
mod mail_server;
mod proxy;
mod reading;
mod relay_line;
mod testnet;

pub use connection::{Connection, PathInfo, MessageStream};
pub use endpoint::{Endpoint, EndpointAddress, EndpointConfig, Relay, default_relays, probe_relay};
pub use board::{Dht, Found, Nostr, NostrEvent, NostrFilter, NostrTagFilter, Pkarr, Probe, ed25519_public_key, nostr_public_key};
pub use mail::{FetchedMail, MailAccount, MailPage, MailSecurity, MailServer, Inbox, Mailbox, create_chatmail_account, mail_limit, open_mail, seal_mail};
pub use mail_server::LocalMailServer;
pub use proxy::ProxyBridge;
pub use testnet::{ClassicalPeer, LocalBoardServer, LocalDht, LocalProxy, LocalRelay, ProxyKind};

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
    pub(crate) fn invalid(reason: impl std::fmt::Display) -> Self {
        Self::Invalid { reason: reason.to_string() }
    }

    pub(crate) fn unreachable(reason: impl std::fmt::Display) -> Self {
        Self::Unreachable { reason: reason.to_string() }
    }

    pub(crate) fn closed(reason: impl std::fmt::Display) -> Self {
        Self::Closed { reason: reason.to_string() }
    }

    pub(crate) fn failed(reason: impl std::fmt::Display) -> Self {
        Self::Failed { reason: reason.to_string() }
    }
}
