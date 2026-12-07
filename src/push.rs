use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    sync::{Arc, Mutex},
    time::Duration,
};

use iroh::EndpointId;
use serde::{Deserialize, Serialize};

pub const MAX_TARGETS: usize = 4;
const WAKE: &str = "Something new in Burrow";
const GAP: u64 = 10 * 60;
const TIMEOUT: Duration = Duration::from_secs(10);
const MAX_URL: usize = 512;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum PushTarget {
    Ntfy { url: String },
    Gotify { url: String, token: String },
    UnifiedPush { url: String },
    Webhook { url: String },
}

impl PushTarget {
    fn url(&self) -> &str {
        match self {
            Self::Ntfy { url } | Self::Gotify { url, .. } | Self::UnifiedPush { url } | Self::Webhook { url } => url,
        }
    }

    pub(crate) fn valid(&self) -> bool {
        self.url().len() <= MAX_URL && reachable(self.url()).is_some()
    }
}

pub(crate) fn public(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(ip) => {
            let [a, b, ..] = ip.octets();
            !(ip.is_private()
                || ip.is_loopback()
                || ip.is_link_local()
                || ip.is_multicast()
                || a == 0
                || a >= 240
                || (a == 100 && b & 0xc0 == 64)
                || (a == 198 && b & 0xfe == 18)
                || (a == 192 && b == 0 && ip.octets()[2] == 0))
        }
        IpAddr::V6(ip) => {
            let [a, b, ..] = ip.segments();
            !(ip.is_loopback()
                || ip.is_unspecified()
                || ip.is_unique_local()
                || ip.is_unicast_link_local()
                || ip.is_multicast()
                || a & 0xffc0 == 0xfec0
                || a == 0x2002
                || (a == 0x2001 && b == 0)
                || (a == 0x64 && b == 0xff9b))
        }
    }
}

struct PublicOnly;

impl reqwest::dns::Resolve for PublicOnly {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        let host = name.as_str().to_owned();
        Box::pin(async move {
            let found: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), 0)).await?.filter(|addr| public(addr.ip())).collect();
            if found.is_empty() {
                return Err(format!("{host} has no public address").into());
            }
            Ok(Box::new(found.into_iter()) as reqwest::dns::Addrs)
        })
    }
}

fn reachable(url: &str) -> Option<reqwest::Url> {
    let url = reqwest::Url::parse(url).ok()?;
    if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() {
        return None;
    }
    match url.host()? {
        url::Host::Domain(name) if name.eq_ignore_ascii_case("localhost") || name.ends_with(".local") => None,
        url::Host::Domain(_) => Some(url),
        url::Host::Ipv4(ip) => public(ip.into()).then_some(url),
        url::Host::Ipv6(ip) => public(ip.into()).then_some(url),
    }
}

pub(crate) struct Pusher {
    client: Option<reqwest::Client>,
    last: Mutex<HashMap<EndpointId, u64>>,
    _bridge: Option<crate::proxy::Bridge>,
}

impl Pusher {
    pub(crate) fn stop(&self) {
        if let Some(bridge) = &self._bridge {
            bridge.stop();
        }
    }

    pub(crate) fn new(bridge: Option<crate::proxy::Bridge>) -> Self {
        let roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
        let tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
            .with_safe_default_protocol_versions()
            .map(|builder| builder.with_root_certificates(roots).with_no_client_auth());
        let client = tls.ok().and_then(|tls| {
            let builder =
                reqwest::Client::builder().tls_backend_preconfigured(tls).timeout(TIMEOUT).redirect(reqwest::redirect::Policy::none());
            let builder = match &bridge {
                Some(bridge) => builder.proxy(reqwest::Proxy::all(bridge.url().as_str()).ok()?),
                None => builder.no_proxy().dns_resolver(PublicOnly),
            };
            builder.build().ok()
        });
        Self { client, last: Mutex::default(), _bridge: bridge }
    }

    pub(crate) async fn wake(&self, endpoint: EndpointId, targets: &[PushTarget], now: u64) -> bool {
        let Some(client) = &self.client else { return false };
        {
            let mut last = self.last.lock().expect("last");
            if last.get(&endpoint).is_some_and(|at| now < at.saturating_add(GAP)) {
                return false;
            }
            last.insert(endpoint, now);
        }
        let mut woke = false;
        for target in targets.iter().take(MAX_TARGETS) {
            let Some(url) = reachable(target.url()) else { continue };
            let request = match target {
                PushTarget::Ntfy { .. } => client.post(url).header("Title", "Burrow").body(WAKE),
                PushTarget::Gotify { token, .. } => {
                    let mut url = url;
                    if !url.path().ends_with('/') {
                        url.set_path(&format!("{}/", url.path()));
                    }
                    let Ok(url) = url.join("message") else { continue };
                    client
                        .post(url)
                        .header("X-Gotify-Key", token)
                        .header("Content-Type", "application/json")
                        .body(format!("{{\"title\":\"Burrow\",\"message\":\"{WAKE}\",\"priority\":5}}"))
                }
                PushTarget::UnifiedPush { .. } => client.post(url).header("TTL", "86400").body(WAKE),
                PushTarget::Webhook { .. } => client.post(url).header("Content-Type", "application/json").body("{\"event\":\"wake\"}"),
            };
            woke |= request.send().await.is_ok_and(|response| response.status().is_success());
        }
        woke
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_public_https_targets_are_used() {
        for good in ["https://ntfy.sh/abc", "https://push.example.org/up?x=1", "https://[2001:db8::1]/x"] {
            assert!(PushTarget::Ntfy { url: good.into() }.valid(), "{good}");
        }
        for bad in [
            "http://ntfy.sh/abc",
            "https://localhost/x",
            "https://127.0.0.1/x",
            "https://10.0.0.8/x",
            "https://192.168.1.1/x",
            "https://[::1]/x",
            "https://[fd00::1]/x",
            "https://printer.local/x",
            "https://user:pass@ntfy.sh/x",
            "file:///etc/passwd",
            "not a url",
        ] {
            assert!(!PushTarget::Webhook { url: bad.into() }.valid(), "{bad}");
        }
    }

    #[test]
    fn reserved_ranges_are_not_public() {
        for bad in [
            "0.1.2.3",
            "198.18.0.1",
            "198.19.255.1",
            "240.0.0.1",
            "255.255.255.255",
            "224.0.0.1",
            "192.0.0.8",
            "100.64.0.1",
            "64:ff9b::a00:1",
            "2002:a00:1::",
            "2001:0:a00:1::",
            "fec0::1",
            "ff02::1",
            "::ffff:10.0.0.1",
        ] {
            assert!(!public(bad.parse().unwrap()), "{bad}");
        }
        for good in ["1.1.1.1", "198.20.0.1", "2606:4700::1111"] {
            assert!(public(good.parse().unwrap()), "{good}");
        }
    }

    #[tokio::test]
    async fn a_name_with_only_private_addresses_is_refused() {
        use reqwest::dns::Resolve;
        let name: reqwest::dns::Name = "localhost".parse().unwrap();
        assert!(PublicOnly.resolve(name).await.is_err());
        let pusher = Pusher::new(None);
        let client = pusher.client.as_ref().unwrap();
        let error = client.get("https://localhost:9/").send().await.unwrap_err();
        assert!(format!("{error:?}").contains("no public address"), "{error:?}");
    }
}
