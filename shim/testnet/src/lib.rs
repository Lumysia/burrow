mod mail;
mod network;

pub use mail::LocalMailServer;
pub use network::{ClassicalPeer, LocalBoardServer, LocalDht, LocalProxy, LocalRelay, PeerAddress, ProxyKind};

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum TestnetError {
    #[error("{reason}")]
    Failed { reason: String },
}

impl TestnetError {
    fn new(reason: impl std::fmt::Display) -> Self {
        Self::Failed { reason: reason.to_string() }
    }
}
