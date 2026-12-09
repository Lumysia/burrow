use std::time::Instant;

use futures_util::future::join_all;

use super::*;
use crate::board::Probe;

const PROBE_TIME: Duration = Duration::from_secs(8);

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct DevicePath {
    pub person: String,
    pub device: String,
    pub connected: bool,
    pub relay: Option<String>,
    pub rtt_ms: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct Diagnosis {
    pub proxy: String,
    pub home_relays: Vec<Probe>,
    pub relays: Vec<Probe>,
    pub boards: Vec<Probe>,
    pub addresses: Vec<String>,
    pub devices: Vec<DevicePath>,
}

fn relay_host(url: &RelayUrl) -> String {
    url.host_str().unwrap_or_default().trim_end_matches('.').to_owned()
}

pub(super) async fn probe_relay(client: &reqwest::Client, url: RelayUrl) -> Probe {
    let started = Instant::now();
    let target = relay_host(&url);
    let ping = url.join("ping").map(|u| u.to_string()).unwrap_or_default();
    let answer = tokio::time::timeout(PROBE_TIME, client.get(ping).send()).await;
    let ms = started.elapsed().as_millis() as u64;
    match answer {
        Ok(Ok(response)) => Probe { target, reached: response.status().is_success(), ms, note: response.status().to_string() },
        Ok(Err(error)) => Probe { target, reached: false, ms, note: error.to_string() },
        Err(_) => Probe { target, reached: false, ms, note: "no answer within 8 s".into() },
    }
}

pub(super) fn client(proxy: Option<&url::Url>) -> Option<reqwest::Client> {
    let roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
    let tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
        .with_safe_default_protocol_versions()
        .ok()?
        .with_root_certificates(roots)
        .with_no_client_auth();
    let builder = reqwest::Client::builder().tls_backend_preconfigured(tls).timeout(PROBE_TIME);
    let builder = match proxy {
        Some(url) => builder.proxy(reqwest::Proxy::all(url.clone()).ok()?),
        None => builder.no_proxy(),
    };
    builder.build().ok()
}

impl Node {
    pub async fn diagnose(&self) -> Diagnosis {
        let home_relays: Vec<Probe> = self
            .endpoint
            .home_relay_status()
            .get()
            .into_iter()
            .map(|status| Probe {
                target: relay_host(status.url()),
                reached: status.is_connected(),
                ms: 0,
                note: status.last_error().map(|e| e.to_string()).unwrap_or_default(),
            })
            .collect();
        let urls: Vec<RelayUrl> = self.relay_map.urls();
        let relays = match self.probe_client() {
            Some(client) => join_all(urls.into_iter().map(|url| probe_relay(&client, url))).await,
            None => Vec::new(),
        };
        let home_relays: Vec<Probe> = home_relays
            .into_iter()
            .map(|home: Probe| {
                let ms = relays.iter().find(|r| r.target == home.target).map_or(0, |r| r.ms);
                Probe { ms, ..home }
            })
            .collect();
        let boards = match self.records() {
            Some(records) => records.probe().await,
            None => Vec::new(),
        };
        let addresses = self.endpoint.addr().ip_addrs().map(ToString::to_string).collect();
        let mut devices = Vec::new();
        let friends: Vec<(PersonId, DeviceList)> = self.circle().friends().map(|(p, f)| (*p, f.list.clone())).collect();
        let own = self.own_list().map(|list| (list.person(), list));
        for (person, list) in friends.into_iter().chain(own) {
            for entry in list.devices().iter().filter(|e| e.device.endpoint != self.id()) {
                let endpoint = entry.device.endpoint;
                let session = self.cached(&endpoint, None).await;
                let chosen = session.as_ref().and_then(|s| {
                    let paths = s.connection().paths();
                    let path = paths.iter().find(|p| p.is_selected())?;
                    let relay = match path.remote_addr() {
                        iroh::TransportAddr::Relay(url) => Some(relay_host(url)),
                        _ => None,
                    };
                    Some((relay, path.rtt().as_millis() as u64))
                });
                devices.push(DevicePath {
                    person: person.to_text(),
                    device: endpoint.to_z32(),
                    connected: self.connected(&endpoint),
                    relay: chosen.as_ref().and_then(|(relay, _)| relay.clone()),
                    rtt_ms: chosen.map(|(_, rtt)| rtt),
                });
            }
        }
        Diagnosis { proxy: self.settings().proxy.to_string(), home_relays, relays, boards, addresses, devices }
    }
}
