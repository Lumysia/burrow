use std::collections::{BTreeMap, BTreeSet};

use super::*;

pub(super) const CHECK: Duration = if cfg!(test) { Duration::from_millis(500) } else { Duration::from_secs(30) };
const PROBE_EVERY: Duration = if cfg!(test) { Duration::from_secs(2) } else { Duration::from_secs(10 * 60) };
const DOWN_CHECKS: u32 = 2;
pub(crate) const MAX_REACH: usize = 32;

#[derive(Default)]
pub(super) struct Home {
    reached: Vec<RelayUrl>,
    theirs: BTreeMap<EndpointId, Vec<RelayUrl>>,
    pub(super) pinned: Option<RelayUrl>,
    set_aside: Vec<(RelayUrl, Arc<RelayConfig>)>,
}

pub(super) fn chosen(mine: &[RelayUrl], theirs: &BTreeMap<EndpointId, Vec<RelayUrl>>) -> Option<RelayUrl> {
    let score = |url: &RelayUrl| theirs.values().filter(|reached| reached.contains(url)).count();
    let best = mine.iter().map(score).max()?;
    let everyone = mine.iter().all(|url| score(url) == best);
    (best > 0 && !everyone).then(|| mine.iter().find(|url| score(url) == best).cloned()).flatten()
}

impl Home {
    pub(super) fn heard(&mut self, device: EndpointId, reached: Vec<RelayUrl>) {
        self.theirs.insert(device, reached);
    }
}

impl Node {
    async fn probe_relays(&self) -> Vec<RelayUrl> {
        let urls: Vec<RelayUrl> = self.relay_map.urls();
        let Some(client) = super::diagnose::client() else { return Vec::new() };
        let mut probes = futures_util::future::join_all(urls.into_iter().map(|url| {
            let client = client.clone();
            async move { (super::diagnose::probe_relay(&client, url.clone()).await, url) }
        }))
        .await;
        probes.retain(|(probe, _)| probe.reached);
        probes.sort_by_key(|(probe, _)| probe.ms);
        probes.into_iter().map(|(_, url)| url).collect()
    }

    async fn pin(&self, home: RelayUrl) {
        let others: Vec<RelayUrl> = self.relay_map.urls::<Vec<_>>().into_iter().filter(|url| *url != home).collect();
        let mut aside = Vec::new();
        for url in others {
            if self.relay_map.get(&url).is_some_and(|config| config.auth_token.is_some()) {
                continue;
            }
            if let Some(config) = self.endpoint.remove_relay(&url).await {
                aside.push((url, config));
            }
        }
        let mut home_state = self.shared.home.lock().expect("home");
        home_state.set_aside.extend(aside);
        home_state.pinned = Some(home);
    }

    async fn unpin(&self) {
        let aside = {
            let mut home = self.shared.home.lock().expect("home");
            home.pinned = None;
            std::mem::take(&mut home.set_aside)
        };
        for (url, config) in aside {
            self.endpoint.insert_relay(url, config).await;
        }
    }

    fn home_up(&self) -> bool {
        self.endpoint.home_relay_status().get().iter().any(|status| status.is_connected())
    }
}

pub(super) async fn choose_home(node: std::sync::Weak<Node>) {
    let mut probed_at: Option<tokio::time::Instant> = None;
    let mut down = 0;
    loop {
        tokio::time::sleep(CHECK).await;
        let Some(node) = node.upgrade() else { return };
        if node.relay_map.is_empty() {
            continue;
        }
        if probed_at.is_none_or(|at| at.elapsed() >= PROBE_EVERY) {
            let reached = node.probe_relays().await;
            let changed = {
                let mut home = node.shared.home.lock().expect("home");
                let changed = home.reached != reached;
                home.reached = reached.clone();
                changed
            };
            if changed {
                let wire = Wire::Reach(reached.iter().map(ToString::to_string).collect());
                for session in node.shared.open_sessions().into_iter().filter(|s| node.shared.member(s.peer())) {
                    let _ = write(&session, &wire).await;
                }
            }
            probed_at = Some(tokio::time::Instant::now());
        }
        if node.relay_map.len() < 2 {
            continue;
        }
        let (pinned, want) = {
            let home = node.shared.home.lock().expect("home");
            let known: BTreeSet<EndpointId> = node.known_devices();
            let theirs = home.theirs.iter().filter(|(d, _)| known.contains(*d)).map(|(d, r)| (*d, r.clone())).collect();
            (home.pinned.clone(), chosen(&home.reached, &theirs))
        };
        down = if node.home_up() { 0 } else { down + 1 };
        if pinned.is_some() && (down >= DOWN_CHECKS || want != pinned) {
            tracing::debug!(target: "burrow", ?pinned, ?want, down, "letting go of the chosen home relay");
            node.unpin().await;
            down = 0;
            probed_at = None;
            continue;
        }
        if pinned.is_none()
            && let Some(want) = want
        {
            tracing::debug!(target: "burrow", %want, "choosing the home relay friends reach");
            node.pin(want).await;
        }
    }
}

impl Node {
    fn known_devices(&self) -> BTreeSet<EndpointId> {
        let circle = self.circle();
        let mut known: BTreeSet<EndpointId> =
            circle.friends().flat_map(|(_, f)| f.list.devices().iter().map(|e| e.device.endpoint).collect::<Vec<_>>()).collect();
        if let Some(list) = self.own_list() {
            known.extend(list.devices().iter().map(|e| e.device.endpoint));
        }
        known.remove(&self.id());
        known
    }
}

pub(super) async fn send_reach(session: &Session, shared: &Shared) {
    let reached = shared.home.lock().expect("home").reached.clone();
    if !reached.is_empty() {
        let _ = write(session, &Wire::Reach(reached.iter().map(ToString::to_string).collect())).await;
    }
}

#[cfg(test)]
#[test]
fn the_home_is_the_relay_most_friends_reach_and_only_when_it_matters() {
    let url = |n: u8| -> RelayUrl { format!("https://r{n}.example.org/").parse().unwrap() };
    let device = |n: u8| iroh::SecretKey::from_bytes(&[n; 32]).public();
    let mut theirs = BTreeMap::new();
    assert_eq!(chosen(&[url(1), url(2)], &theirs), None, "no reports: iroh's nearest");
    theirs.insert(device(1), vec![url(2)]);
    theirs.insert(device(2), vec![url(2), url(3)]);
    assert_eq!(chosen(&[url(1), url(2)], &theirs), Some(url(2)));
    assert_eq!(chosen(&[url(1), url(3)], &theirs), Some(url(3)));
    theirs.insert(device(3), vec![url(1)]);
    theirs.insert(device(4), vec![url(1)]);
    assert_eq!(chosen(&[url(1), url(2)], &theirs), None, "a tie for all: iroh's nearest");
}
