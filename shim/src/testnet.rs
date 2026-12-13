use std::{sync::Arc, time::Duration};

use iroh::{RelayConfig, RelayMap, RelayMode, RelayUrl, endpoint::presets};
use iroh_relay::server::{RelayConfig as ServerRelay, RelayUrls, Server, ServerConfig};
use rustls::crypto::{CryptoProvider, aws_lc_rs};
use tokio::sync::Mutex;

use crate::{EndpointAddress, ShimError};

#[derive(uniffi::Object)]
pub struct LocalRelay {
    url: String,
    server: Mutex<Option<Server>>,
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalRelay {
    #[uniffi::constructor]
    pub async fn start() -> Result<Arc<Self>, ShimError> {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").map_err(ShimError::failed)?;
        let url = format!("http://{}/", listener.local_addr().map_err(ShimError::failed)?);
        let mut relay = ServerRelay::from_http_listener(listener).map_err(ShimError::failed)?;
        relay.relay_urls = Some(RelayUrls::new([url.parse().map_err(ShimError::failed)?]).map_err(ShimError::failed)?);
        let mut config = ServerConfig::default();
        config.relay = Some(relay);
        let server = Server::spawn(config).await.map_err(ShimError::failed)?;
        Ok(Arc::new(Self { url, server: Mutex::new(Some(server)) }))
    }

    pub fn url(&self) -> String {
        self.url.clone()
    }

    pub async fn stop(&self) {
        if let Some(server) = self.server.lock().await.take() {
            let _ = server.shutdown().await;
        }
    }
}

#[derive(uniffi::Object)]
pub struct ClassicalPeer {
    inner: iroh::Endpoint,
    alpn: Vec<u8>,
}

#[uniffi::export(async_runtime = "tokio")]
impl ClassicalPeer {
    #[uniffi::constructor]
    pub async fn start(relay: String, alpn: Vec<u8>) -> Result<Arc<Self>, ShimError> {
        let classical = CryptoProvider { kx_groups: vec![aws_lc_rs::kx_group::X25519], ..aws_lc_rs::default_provider() };
        let url: RelayUrl = relay.parse().map_err(ShimError::invalid)?;
        let inner = iroh::Endpoint::builder(presets::Minimal)
            .crypto_provider(Arc::new(classical))
            .alpns(vec![alpn.clone()])
            .relay_mode(RelayMode::Custom(RelayMap::from_iter([RelayConfig::from(url)])))
            .clear_address_lookup()
            .bind()
            .await
            .map_err(ShimError::failed)?;
        Ok(Arc::new(Self { inner, alpn }))
    }

    pub async fn address(&self) -> EndpointAddress {
        let _ = tokio::time::timeout(PATIENCE, self.inner.online()).await;
        crate::endpoint::address(self.inner.addr())
    }

    pub async fn dial(&self, to: EndpointAddress) -> bool {
        let Ok(addr) = crate::endpoint::endpoint_addr(&to) else { return false };
        matches!(tokio::time::timeout(PATIENCE, self.inner.connect(addr, &self.alpn)).await, Ok(Ok(_)))
    }

    pub async fn accepts_one(&self) -> bool {
        let attempt = async {
            let incoming = self.inner.accept().await?;
            incoming.await.ok()
        };
        matches!(tokio::time::timeout(PATIENCE, attempt).await, Ok(Some(_)))
    }

    pub async fn close(&self) {
        self.inner.close().await;
    }
}

const PATIENCE: Duration = Duration::from_secs(5);
