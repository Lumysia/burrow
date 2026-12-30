use std::{
    net::{Ipv4Addr, Ipv6Addr},
    sync::{Arc, Mutex},
    time::Duration,
};

use iroh::{
    EndpointAddr, PublicKey, RelayConfig, RelayMap, RelayUrl, SecretKey, TransportAddr, Watcher,
    endpoint::RelayStatus,
    endpoint::{BindOpts, ControllerFactory, IdleTimeout, QuicTransportConfig, VarInt, presets},
};
use noq_proto::congestion::{Bbr3Config, CubicConfig};
use rustls::crypto::{CryptoProvider, aws_lc_rs};
use tokio::task::JoinSet;

use crate::{Connection, ProxyBridge, ShimError, board::round_trip, frames::FRAMES_AT_ONCE};

#[derive(uniffi::Record)]
pub struct Relay {
    pub url: String,
    pub token: Option<String>,
}

#[derive(uniffi::Enum, Clone, Copy, Debug)]
pub enum Congestion {
    Cubic,
    Bbr3,
}

impl Congestion {
    fn factory(self) -> Arc<dyn ControllerFactory + Send + Sync> {
        match self {
            Self::Cubic => Arc::new(CubicConfig::default()),
            Self::Bbr3 => Arc::new(Bbr3Config::default()),
        }
    }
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
    pub congestion: Congestion,
    pub datagram_queue: u64,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct EndpointAddress {
    pub id: Vec<u8>,
    pub relays: Vec<String>,
    pub direct: Vec<String>,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct HomeRelay {
    pub url: String,
    pub is_connected: bool,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct NetReport {
    pub udp_v4: bool,
    pub udp_v6: bool,
    pub port_varies_v4: Option<bool>,
    pub port_varies_v6: Option<bool>,
    pub sign_in_page: Option<bool>,
}

#[derive(uniffi::Object)]
pub struct Endpoint {
    id: PublicKey,
    inner: Mutex<Option<iroh::Endpoint>>,
    handshakes: tokio::sync::Mutex<JoinSet<Option<iroh::endpoint::Connection>>>,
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

const HANDSHAKES: usize = 256;
const HANDSHAKES_UNPROVEN: usize = 32;
const HANDSHAKE_PATIENCE: Duration = Duration::from_secs(10);

const OWN_PORTS: std::ops::Range<u16> = 16384..32768;
const OWN_PORT_PATIENCE: Duration = Duration::from_millis(500);
const OWN_PORT_RETRY: Duration = Duration::from_millis(25);

fn on_own_port(builder: iroh::endpoint::Builder, secret: &[u8; 32]) -> Result<iroh::endpoint::Builder, ShimError> {
    let id = SecretKey::from_bytes(secret).public();
    let [high, low, ..] = *id.as_bytes();
    let port = OWN_PORTS.start + u16::from_be_bytes([high, low]) % OWN_PORTS.len() as u16;
    builder
        .bind_addr((Ipv4Addr::UNSPECIFIED, port))
        .and_then(|builder| builder.bind_addr_with_opts((Ipv6Addr::UNSPECIFIED, port), BindOpts::default().set_is_required(false)))
        .map_err(ShimError::invalid)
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
                let mut base = RelayConfig::from(url);
                if base.url.scheme() == "http" {
                    base.quic = None;
                }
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
            .congestion_controller_factory(config.congestion.factory())
            .datagram_send_buffer_size(config.datagram_queue as usize)
            .max_concurrent_uni_streams(VarInt::from_u32(FRAMES_AT_ONCE))
            .build();
        let builder = || -> Result<iroh::endpoint::Builder, ShimError> {
            let mut builder = iroh::Endpoint::builder(presets::Minimal)
                .crypto_provider(post_quantum_only())
                .secret_key(SecretKey::from_bytes(&secret))
                .alpns(vec![config.alpn.clone()])
                .relay_mode(relay_mode.clone())
                .transport_config(transport.clone())
                .clear_address_lookup();
            if let Some(bridge) = &config.proxy {
                builder = builder.proxy_url(bridge.url().parse().map_err(ShimError::invalid)?);
            }
            Ok(builder)
        };
        let inner = if config.direct {
            let mut bound = on_own_port(builder()?, &secret)?.bind().await;
            let patience = tokio::time::Instant::now() + OWN_PORT_PATIENCE;
            while bound.is_err() && tokio::time::Instant::now() < patience {
                tokio::time::sleep(OWN_PORT_RETRY).await;
                bound = on_own_port(builder()?, &secret)?.bind().await;
            }
            match bound {
                Ok(inner) => Ok(inner),
                Err(_) => builder()?.bind().await,
            }
        } else {
            builder()?.clear_ip_transports().portmapper_config(iroh::endpoint::PortmapperConfig::Disabled).bind().await
        }
        .map_err(ShimError::failed)?;
        let finding = config.proxy.map(|bridge| tokio::spawn(find_home_through(bridge, inner.clone(), relays)));
        Ok(Arc::new(Self { id: inner.id(), inner: Mutex::new(Some(inner)), handshakes: Default::default(), alpn: config.alpn, finding }))
    }

    pub fn id(&self) -> Vec<u8> {
        self.id.as_bytes().to_vec()
    }

    pub fn address(&self) -> EndpointAddress {
        self.open().map_or_else(|| address(EndpointAddr::new(self.id)), |inner| address(inner.addr()))
    }

    pub fn local_port(&self) -> Option<u16> {
        self.open()?.bound_sockets().iter().find(|socket| socket.is_ipv4()).map(|socket| socket.port())
    }

    pub async fn address_changed(&self, known: EndpointAddress, within_ms: u64) -> EndpointAddress {
        let Some(inner) = self.open() else { return known };
        let mut watcher = inner.watch_addr();
        let changed = async {
            loop {
                let current = address(watcher.get());
                if current != known || watcher.updated().await.is_err() {
                    return current;
                }
            }
        };
        tokio::select! {
            current = changed => current,
            () = tokio::time::sleep(Duration::from_millis(within_ms)) => address(inner.addr()),
            _ = inner.closed() => known.clone(),
        }
    }

    pub fn home_relays(&self) -> Vec<HomeRelay> {
        let Some(inner) = self.open() else { return Vec::new() };
        inner.home_relay_status().get().iter().map(|status| HomeRelay { url: status.url().to_string(), is_connected: status.is_connected() }).collect()
    }

    pub async fn net_report(&self, within_ms: u64) -> Option<NetReport> {
        let mut reports = self.open()?.net_report();
        let report = tokio::time::timeout(Duration::from_millis(within_ms), reports.initialized()).await.ok()?;
        Some(NetReport {
            udp_v4: report.udp_v4,
            udp_v6: report.udp_v6,
            port_varies_v4: report.mapping_varies_by_dest_ipv4,
            port_varies_v6: report.mapping_varies_by_dest_ipv6,
            sign_in_page: report.captive_portal,
        })
    }

    pub async fn connect(&self, to: EndpointAddress) -> Result<Arc<Connection>, ShimError> {
        let addr = endpoint_addr(&to)?;
        let inner = self.open().ok_or_else(|| ShimError::unreachable("the endpoint is closed"))?;
        let connection = inner.connect(addr, &self.alpn).await.map_err(ShimError::unreachable)?;
        Ok(Arc::new(Connection::new(connection)))
    }

    pub async fn accept(&self) -> Option<Arc<Connection>> {
        let inner = self.open()?;
        let mut handshakes = self.handshakes.lock().await;
        loop {
            tokio::select! {
                Some(done) = handshakes.join_next() => {
                    if let Ok(Some(connection)) = done {
                        return Some(Arc::new(Connection::new(connection)));
                    }
                }
                incoming = inner.accept() => {
                    let incoming = incoming?;
                    match handshakes.len() {
                        HANDSHAKES.. => incoming.refuse(),
                        HANDSHAKES_UNPROVEN.. if !incoming.remote_addr_validated() => drop(incoming.retry()),
                        _ => drop(handshakes.spawn(async move { tokio::time::timeout(HANDSHAKE_PATIENCE, incoming.into_future()).await.ok()?.ok() })),
                    }
                }
            }
        }
    }

    pub async fn close(&self) {
        self.stop_finding();
        if let Some(inner) = self.open() {
            inner.close().await;
        }
        self.handshakes.lock().await.shutdown().await;
        self.inner.lock().expect("poisoned").take();
    }
}

impl Endpoint {
    fn open(&self) -> Option<iroh::Endpoint> {
        self.inner.lock().expect("poisoned").clone()
    }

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

pub fn address(addr: EndpointAddr) -> EndpointAddress {
    EndpointAddress {
        id: addr.id.as_bytes().to_vec(),
        relays: addr.relay_urls().map(ToString::to_string).collect(),
        direct: addr.ip_addrs().map(ToString::to_string).collect(),
    }
}

pub fn endpoint_addr(address: &EndpointAddress) -> Result<EndpointAddr, ShimError> {
    let id: [u8; 32] = address.id.as_slice().try_into().map_err(|_| ShimError::invalid("endpoint id must be 32 bytes"))?;
    let id = PublicKey::from_bytes(&id).map_err(ShimError::invalid)?;
    let relays = address.relays.iter().map(|url| url.parse().map(TransportAddr::Relay).map_err(ShimError::invalid));
    let direct = address.direct.iter().map(|ip| ip.parse().map(TransportAddr::Ip).map_err(ShimError::invalid));
    Ok(EndpointAddr::from_parts(id, relays.chain(direct).collect::<Result<Vec<_>, _>>()?))
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn probe_relay(url: String, proxy: Option<String>) -> Option<u64> {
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
    round_trip(&builder.build().ok()?, ping, |status| status.is_success()).await
}
