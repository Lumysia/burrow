mod connection;
mod endpoint;
mod testnet;

pub use connection::{Connection, PathInfo, MessageStream};
pub use endpoint::{Endpoint, EndpointAddress, EndpointConfig, Relay, default_relays};
pub use testnet::{ClassicalPeer, LocalRelay};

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
