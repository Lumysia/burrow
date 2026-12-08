use std::collections::{BTreeMap, BTreeSet};

use super::*;

pub(super) const CHECK: Duration = if cfg!(test) { Duration::from_millis(500) } else { Duration::from_secs(30) };
const PROBE_EVERY: Duration = if cfg!(test) { Duration::from_secs(2) } else { Duration::from_secs(10 * 60) };
const DOWN_CHECKS: u32 = 2;
pub(crate) const MAX_REACH: usize = 32;

const KEEP_WITHIN: u32 = 120;
const BUCKET_MS: u32 = 250;

pub(super) type Reached = Vec<(RelayUrl, u32)>;

#[derive(Default)]
pub(super) struct Home {
    reached: Reached,
    theirs: BTreeMap<EndpointId, Reached>,
    pub(super) pinned: Option<RelayUrl>,
    set_aside: Vec<(RelayUrl, Arc<RelayConfig>)>,
}

fn cost(url: &RelayUrl, mine: u32, theirs: &BTreeMap<EndpointId, Reached>) -> (usize, u32) {
    let mut times: Vec<u32> = theirs.values().filter_map(|reached| reached.iter().find(|(u, _)| u == url).map(|(_, ms)| *ms)).collect();
    times.sort_unstable();
    let median = times.get(times.len() / 2).copied().unwrap_or(0);
    (times.len(), mine.saturating_add(median))
}

pub(super) fn chosen(mine: &Reached, theirs: &BTreeMap<EndpointId, Reached>, current: Option<&RelayUrl>) -> Option<RelayUrl> {
    if theirs.is_empty() {
        return None;
    }
    let ranked: Vec<(&RelayUrl, (usize, u32))> = mine.iter().map(|(url, ms)| (url, cost(url, *ms, theirs))).collect();
    let (best, (reach, time)) = ranked.iter().max_by(|a, b| a.1.0.cmp(&b.1.0).then(b.1.1.cmp(&a.1.1)))?;
    if *reach == 0 {
        return None;
    }
    let near_enough = |(r, t): &(usize, u32)| *r == *reach && u64::from(*t) * 100 <= u64::from(*time) * u64::from(KEEP_WITHIN);
    match current.and_then(|c| ranked.iter().find(|(url, _)| *url == c)) {
        Some((url, kept)) if near_enough(kept) => Some((*url).clone()),
        _ => Some((*best).clone()),
    }
}

fn worth_telling(before: &Reached, now: &Reached) -> bool {
    before.len() != now.len() || before.iter().zip(now).any(|((a, x), (b, y))| a != b || x / BUCKET_MS != y / BUCKET_MS)
}

fn wire(reached: &Reached) -> Wire {
    Wire::Reach(reached.iter().map(|(url, ms)| (url.to_string(), *ms)).collect())
}

impl Home {
    pub(super) fn heard(&mut self, device: EndpointId, reached: Reached) {
        self.theirs.insert(device, reached);
    }
}

impl Node {
    async fn probe_relays(&self) -> Reached {
        let urls: Vec<RelayUrl> = self.relay_map.urls();
        let Some(client) = super::diagnose::client() else { return Vec::new() };
        let mut probes = futures_util::future::join_all(urls.into_iter().map(|url| {
            let client = client.clone();
            async move { (super::diagnose::probe_relay(&client, url.clone()).await, url) }
        }))
        .await;
        probes.retain(|(probe, _)| probe.reached);
        probes.sort_by_key(|(probe, _)| probe.ms);
        probes.into_iter().map(|(probe, url)| (url, u32::try_from(probe.ms).unwrap_or(u32::MAX))).collect()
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
                let changed = worth_telling(&home.reached, &reached);
                home.reached = reached.clone();
                changed
            };
            if changed {
                let wire = wire(&reached);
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
            let current = home.pinned.clone().or_else(|| node.endpoint.home_relay_status().get().first().map(|s| s.url().clone()));
            (home.pinned.clone(), chosen(&home.reached, &theirs, current.as_ref()))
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
        let _ = write(session, &wire(&reached)).await;
    }
}

#[cfg(test)]
#[test]
fn the_home_is_the_relay_most_friends_reach_then_the_quickest_for_both_sides() {
    let url = |n: u8| -> RelayUrl { format!("https://r{n}.example.org/").parse().unwrap() };
    let device = |n: u8| iroh::SecretKey::from_bytes(&[n; 32]).public();
    let mut theirs = BTreeMap::new();
    let mine = vec![(url(1), 100), (url(2), 300)];
    assert_eq!(chosen(&mine, &theirs, None), None, "no reports: iroh's nearest");
    theirs.insert(device(1), vec![(url(2), 900)]);
    assert_eq!(chosen(&mine, &theirs, None), Some(url(2)), "more friends reach it");
    theirs.insert(device(1), vec![(url(1), 1_500), (url(2), 400)]);
    assert_eq!(chosen(&mine, &theirs, Some(&url(1))), Some(url(2)), "300+400 beats 100+1500");
    theirs.insert(device(1), vec![(url(1), 600), (url(2), 380)]);
    assert_eq!(chosen(&mine, &theirs, Some(&url(1))), Some(url(1)), "700 is within a fifth of 680: stay");
    assert_eq!(chosen(&mine, &theirs, None), Some(url(2)));
}
