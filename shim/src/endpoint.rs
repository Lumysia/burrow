use std::{sync::Arc, time::Duration};

use iroh::{
    EndpointAddr, PublicKey, RelayConfig, RelayMap, RelayUrl, SecretKey, TransportAddr, Watcher,
    endpoint::RelayStatus,
    endpoint::{IdleTimeout, QuicTransportConfig, presets},
};
use rustls::crypto::{CryptoProvider, aws_lc_rs};

use crate::{Connection, ProxyBridge, ShimError};

#[derive(uniffi::Record)]
pub struct Relay {
    pub url: String,
    pub token: Option<String>,
}

#[derive(uniffi::Record)]
pub struct EndpointConfig {
    pub secret_key: Vec<u8>,
    pub alpn: Vec<u8>,
    pub relays: Vec<Relay>,
    pub proxy: Option<Arc<ProxyBridge>>,
    pub direct: bool,
    pub keep_alive_ms: u64,
    pub idle_timeout_ms: u64,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct EndpointAddress {
    pub id: Vec<u8>,
    pub relays: Vec<String>,
    pub direct: Vec<String>,
}

#[derive(uniffi::Object)]
pub struct Endpoint {
    inner: iroh::Endpoint,
    alpn: Vec<u8>,
    finding: Option<tokio::task::JoinHandle<()>>,
}

#[uniffi::export]
pub fn default_relays() -> Vec<String> {
    iroh::RelayMode::Default.relay_map().urls::<Vec<RelayUrl>>().iter().map(ToString::to_string).collect()
}

pub(crate) fn post_quantum_only() -> Arc<CryptoProvider> {
    Arc::new(CryptoProvider { kx_groups: vec![aws_lc_rs::kx_group::X25519MLKEM768], ..aws_lc_rs::default_provider() })
}

#[uniffi::export(async_runtime = "tokio")]
impl Endpoint {
    #[uniffi::constructor]
    pub async fn bind(config: EndpointConfig) -> Result<Arc<Self>, ShimError> {
        let secret: [u8; 32] = config.secret_key.as_slice().try_into().map_err(|_| ShimError::invalid("secret key must be 32 bytes"))?;
        let relays = config
            .relays
            .iter()
            .map(|relay| {
                let url: RelayUrl = relay.url.parse().map_err(ShimError::invalid)?;
                let base = RelayConfig::from(url);
                Ok(match &relay.token {
                    Some(token) => base.with_auth_token(token.clone()),
                    None => base,
                })
            })
            .collect::<Result<Vec<_>, ShimError>>()?;
        let relay_mode = if relays.is_empty() { iroh::RelayMode::Disabled } else { iroh::RelayMode::Custom(RelayMap::from_iter(relays.clone())) };
        let idle = IdleTimeout::try_from(Duration::from_millis(config.idle_timeout_ms)).map_err(ShimError::invalid)?;
        let transport = QuicTransportConfig::builder()
            .keep_alive_interval(Duration::from_millis(config.keep_alive_ms))
            .max_idle_timeout(Some(idle))
            .build();
        let mut builder = iroh::Endpoint::builder(presets::Minimal)
            .crypto_provider(post_quantum_only())
            .secret_key(SecretKey::from_bytes(&secret))
            .alpns(vec![config.alpn.clone()])
            .relay_mode(relay_mode)
            .transport_config(transport)
            .clear_address_lookup();
        if let Some(bridge) = &config.proxy {
            builder = builder.proxy_url(bridge.url().parse().map_err(ShimError::invalid)?);
        }
        if !config.direct {
            builder = builder.clear_ip_transports().portmapper_config(iroh::endpoint::PortmapperConfig::Disabled);
        }
        let inner = builder.bind().await.map_err(ShimError::failed)?;
        let finding = config.proxy.map(|bridge| tokio::spawn(find_home_through(bridge, inner.clone(), relays)));
        Ok(Arc::new(Self { inner, alpn: config.alpn, finding }))
    }

    pub fn id(&self) -> Vec<u8> {
        self.inner.id().as_bytes().to_vec()
    }

    pub fn address(&self) -> EndpointAddress {
        address(self.inner.addr())
    }

    pub async fn address_changed(&self, known: EndpointAddress, within_ms: u64) -> EndpointAddress {
        let mut watcher = self.inner.watch_addr();
        let changed = async {
            loop {
                let current = address(watcher.get());
                if current != known || watcher.updated().await.is_err() {
                    return current;
                }
            }
        };
        match tokio::time::timeout(Duration::from_millis(within_ms), changed).await {
            Ok(current) => current,
            Err(_) => address(self.inner.addr()),
        }
    }

    pub async fn connect(&self, to: EndpointAddress) -> Result<Arc<Connection>, ShimError> {
        let addr = endpoint_addr(&to)?;
        let connection = self.inner.connect(addr, &self.alpn).await.map_err(ShimError::unreachable)?;
        Ok(Arc::new(Connection::new(connection)))
    }

    pub async fn accept(&self) -> Option<Arc<Connection>> {
        loop {
            let incoming = self.inner.accept().await?;
            if let Ok(connection) = incoming.await {
                return Some(Arc::new(Connection::new(connection)));
            }
        }
    }

    pub async fn close(&self) {
        self.stop_finding();
        self.inner.close().await;
    }
}

impl Endpoint {
    fn stop_finding(&self) {
        if let Some(finding) = &self.finding {
            finding.abort();
        }
    }
}

impl Drop for Endpoint {
    fn drop(&mut self) {
        self.stop_finding();
    }
}

async fn find_home_through(bridge: Arc<ProxyBridge>, endpoint: iroh::Endpoint, relays: Vec<RelayConfig>) {
    let targets: Vec<(String, u16)> = relays.iter().filter_map(|relay| Some((relay.url.host_str()?.to_owned(), relay.url.port_or_known_default()?))).collect();
    let mut status = endpoint.home_relay_status();
    loop {
        if !status.get().iter().any(RelayStatus::is_connected) {
            let (_warming, mut warmed) = bridge.warm(&targets);
            loop {
                tokio::select! {
                    changed = status.updated() => match changed {
                        Err(_) => return,
                        Ok(now) if now.iter().any(RelayStatus::is_connected) => break,
                        Ok(_) => {}
                    },
                    Some(index) = warmed.recv() => {
                        if status.get().is_empty() {
                            report_again(&endpoint, &relays[index]).await;
                        }
                    }
                }
            }
        }
        if status.updated().await.is_err() {
            return;
        }
    }
}

async fn report_again(endpoint: &iroh::Endpoint, relay: &RelayConfig) {
    endpoint.insert_relay(relay.url.clone(), Arc::new(relay.clone())).await;
}

pub(crate) fn address(addr: EndpointAddr) -> EndpointAddress {
    EndpointAddress {
        id: addr.id.as_bytes().to_vec(),
        relays: addr.relay_urls().map(ToString::to_string).collect(),
        direct: addr.ip_addrs().map(ToString::to_string).collect(),
    }
}

pub(crate) fn endpoint_addr(address: &EndpointAddress) -> Result<EndpointAddr, ShimError> {
    let id: [u8; 32] = address.id.as_slice().try_into().map_err(|_| ShimError::invalid("endpoint id must be 32 bytes"))?;
    let id = PublicKey::from_bytes(&id).map_err(ShimError::invalid)?;
    let relays = address.relays.iter().map(|url| url.parse().map(TransportAddr::Relay).map_err(ShimError::invalid));
    let direct = address.direct.iter().map(|ip| ip.parse().map(TransportAddr::Ip).map_err(ShimError::invalid));
    Ok(EndpointAddr::from_parts(id, relays.chain(direct).collect::<Result<Vec<_>, _>>()?))
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn probe_relay(url: String, proxy: Option<String>) -> crate::Probe {
    let started = std::time::Instant::now();
    let reached = async {
        let ping = url::Url::parse(&url).ok()?.join("ping").ok()?;
        let tls = rustls::ClientConfig::builder_with_provider(post_quantum_only())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .ok()?
            .with_root_certificates(rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() })
            .with_no_client_auth();
        let mut builder = reqwest::Client::builder().tls_backend_preconfigured(tls).timeout(Duration::from_secs(8));
        if let Some(proxy) = proxy {
            builder = builder.proxy(reqwest::Proxy::all(proxy).ok()?);
        }
        builder.build().ok()?.get(ping).send().await.ok().map(|response| response.status().is_success())
    };
    crate::Probe { target: url.clone(), reached: reached.await.unwrap_or(false), millis: started.elapsed().as_millis() as u64 }
}
