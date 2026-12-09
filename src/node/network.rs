use super::*;
use crate::board::Probe;

pub fn default_relays() -> Vec<String> {
    RelayMode::Default.relay_map().urls::<Vec<RelayUrl>>().iter().map(ToString::to_string).collect()
}

pub fn default_boards() -> Vec<String> {
    crate::NOSTR_RELAYS.iter().map(ToString::to_string).collect()
}

pub fn default_pkarr_relays() -> Vec<String> {
    crate::PKARR_RELAYS.iter().map(ToString::to_string).collect()
}

fn unreached(target: &str, note: String) -> Probe {
    Probe { target: target.into(), reached: false, ms: 0, note }
}

impl Node {
    pub fn settings(&self) -> Settings {
        self.settings.read().expect("settings").clone()
    }

    pub(super) fn probe_client(&self) -> Option<reqwest::Client> {
        super::diagnose::client(self._bridge.as_ref().map(|bridge| bridge.url()))
    }

    pub async fn follow_proxy_now(&self) {
        let route = self.settings().proxy;
        if route.refresh() {
            tracing::info!(target: "burrow", proxy = %route, "the system proxy changed");
            self.endpoint.network_change().await;
        }
    }

    pub async fn probe_relay(&self, url: &str) -> Probe {
        let config = match settings::relay(url.trim()) {
            Ok(config) => config,
            Err(_) => return unreached(url, "not a relay URL".into()),
        };
        match self.probe_client() {
            Some(client) => super::diagnose::probe_relay(&client, config.url.clone()).await,
            None => unreached(url, "no HTTPS client".into()),
        }
    }

    pub async fn probe_board(&self, url: &str) -> Probe {
        let proxy = self.settings().proxy;
        match crate::board::Nostr::new(&[url.trim().to_string()], proxy) {
            Ok(nostr) => {
                use crate::board::Board;
                nostr.probe().await.into_iter().next().unwrap_or_else(|| unreached(url, "not a Nostr relay URL".into()))
            }
            Err(_) => unreached(url, "not a Nostr relay URL".into()),
        }
    }

    pub async fn probe_pkarr_relay(&self, url: &str) -> Probe {
        use crate::board::Board;
        match crate::board::Pkarr::new(&[url.trim().to_string()], self.settings().proxy) {
            Ok(pkarr) => pkarr.probe().await.into_iter().next().unwrap_or_else(|| unreached(url, "not a pkarr relay URL".into())),
            Err(_) => unreached(url, "not a pkarr relay URL".into()),
        }
    }

    pub async fn set_network(&self, relays: Relays, nostr: Vec<String>, pkarr: Vec<String>) -> Result<(), Error> {
        let mut settings = self.settings();
        if self._bridge.is_some() && !settings.direct_too && relays == Relays::None {
            return Err(Error::Refused("behind a proxy every connection goes through a relay; keep at least one".into()));
        }
        let wanted = settings::relay_mode(&relays)?.relay_map();
        crate::board::Nostr::new(&nostr, settings.proxy.clone())?;
        crate::board::Pkarr::new(&pkarr, settings.proxy.clone())?;
        for url in self.relay_map.urls::<Vec<RelayUrl>>() {
            if !wanted.contains(&url) {
                self.endpoint.remove_relay(&url).await;
                self.relay_map.remove(&url);
            }
        }
        for config in wanted.relays::<Vec<Arc<RelayConfig>>>() {
            if self.relay_map.get(&config.url).as_deref() != Some(&*config) {
                self.endpoint.insert_relay(config.url.clone(), config.clone()).await;
                self.relay_map.insert(config.url.clone(), config);
            }
        }
        let boards_change = settings.nostr != nostr || settings.pkarr != pkarr;
        (settings.relays, settings.nostr, settings.pkarr) = (relays, nostr, pkarr);
        if boards_change {
            let direct = self._bridge.is_none() || settings.direct_too;
            let records = super::boards(&settings, direct)?;
            *self.records.write().expect("records") = records;
            self.shared.reboard.notify_one();
        }
        *self.settings.write().expect("settings") = settings;
        Ok(())
    }
}

const PROXY_CHECK: Duration = Duration::from_secs(30);

pub(super) async fn follow_proxy(node: std::sync::Weak<Node>) {
    loop {
        tokio::time::sleep(PROXY_CHECK).await;
        let Some(node) = node.upgrade() else { return };
        node.follow_proxy_now().await;
    }
}

#[cfg(test)]
#[path = "network_tests.rs"]
mod tests;
