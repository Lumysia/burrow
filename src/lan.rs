use std::{
    collections::{BTreeSet, HashMap},
    net::IpAddr,
    sync::{Arc, Mutex, Weak},
    time::{Duration, Instant},
};

use futures_lite::StreamExt;
use iroh::{EndpointAddr, EndpointId, TransportAddr};
use n0_watcher::Watcher;
use swarm_discovery::{Discoverer, DropGuard, IpClass, Peer};

use crate::{Node, now, records::PERIOD};

const SERVICE: &str = "irohv1";
const HEARD: usize = 512;
const HEARD_FOR: Duration = Duration::from_secs(120);

type Addrs = Vec<(IpAddr, u16)>;

#[derive(Default)]
pub(crate) struct Heard {
    tags: Mutex<HashMap<String, (Addrs, Instant)>>,
}

#[derive(PartialEq)]
struct Announced {
    addrs: BTreeSet<(IpAddr, u16)>,
    secrets: Vec<[u8; 32]>,
    period: u64,
}

impl Heard {
    fn note(&self, tag: &str, addrs: &[(IpAddr, u16)]) {
        let mut tags = self.tags.lock().expect("heard");
        tags.retain(|_, (_, at)| at.elapsed() < HEARD_FOR);
        if tags.len() >= HEARD && !tags.contains_key(tag) {
            return;
        }
        tags.insert(tag.to_owned(), (addrs.to_vec(), Instant::now()));
    }

    pub(crate) fn find(&self, secret: &[u8; 32], endpoint: &EndpointId) -> Option<EndpointAddr> {
        let period = now() / PERIOD;
        let tags = self.tags.lock().expect("heard");
        [period, period.saturating_sub(1)].iter().find_map(|p| {
            let (addrs, at) = tags.get(&tag(secret, *p, endpoint))?;
            (at.elapsed() < HEARD_FOR).then(|| address(*endpoint, addrs))
        })
    }
}

fn address(endpoint: EndpointId, addrs: &[(IpAddr, u16)]) -> EndpointAddr {
    EndpointAddr::from_parts(endpoint, addrs.iter().map(|(ip, port)| TransportAddr::Ip((*ip, *port).into())))
}

pub(crate) fn tag(secret: &[u8; 32], period: u64, endpoint: &EndpointId) -> String {
    let key = blake3::derive_key("burrow lan tag", &[secret.as_slice(), &period.to_be_bytes(), endpoint.as_bytes()].concat());
    data_encoding::BASE32_NOPAD.encode(&key[..20]).to_lowercase()
}

pub(crate) fn wanted(tag: &str, candidates: &[(EndpointId, [u8; 32])]) -> Option<EndpointId> {
    let period = now() / PERIOD;
    candidates.iter().find_map(|(endpoint, secret)| {
        [period, period.saturating_sub(1)].iter().any(|p| self::tag(secret, *p, endpoint) == tag).then_some(*endpoint)
    })
}

pub(crate) async fn announce(node: Weak<Node>, heard: Arc<Heard>) {
    let Some((mut addresses, mut changes)) = node.upgrade().map(|node| (node.endpoint().watch_addr().stream(), node.watch_changes()))
    else {
        return;
    };
    let mut guards: Vec<DropGuard> = Vec::new();
    let mut last: Option<Announced> = None;
    loop {
        let Some(strong) = node.upgrade() else { return };
        let period = now() / PERIOD;
        let addrs: BTreeSet<(IpAddr, u16)> = strong.addr().ip_addrs().map(|addr| (addr.ip(), addr.port())).collect();
        let current = Announced { addrs, secrets: strong.lan_secrets(), period };
        if last.as_ref() != Some(&current) {
            guards.clear();
            let id = strong.id();
            let browse = [crate::suite::random::<32>()];
            let secrets = if current.secrets.is_empty() { &browse[..] } else { &current.secrets[..] };
            for secret in secrets {
                let discoverer = discoverer(tag(secret, period, &id), &current.addrs, node.clone(), heard.clone());
                if let Ok(guard) = discoverer.spawn(&tokio::runtime::Handle::current()) {
                    guards.push(guard);
                }
            }
            last = Some(current);
        }
        drop(strong);
        let next_period = Duration::from_secs((period + 1) * PERIOD - now());
        tokio::select! {
            changed = addresses.next() => if changed.is_none() { return },
            changed = changes.changed() => if changed.is_err() { return },
            _ = tokio::time::sleep(next_period) => {}
        }
    }
}

fn discoverer(tag: String, addrs: &BTreeSet<(IpAddr, u16)>, node: Weak<Node>, heard: Arc<Heard>) -> Discoverer {
    let mut ports: HashMap<u16, Vec<IpAddr>> = HashMap::new();
    for (ip, port) in addrs {
        ports.entry(*port).or_default().push(*ip);
    }
    let found = move |tag: &str, peer: &Peer| {
        if peer.is_expiry() {
            return;
        }
        heard.note(tag, peer.addrs());
        let Some(node) = node.upgrade() else { return };
        if let Some(endpoint) = wanted(tag, &node.lan_candidates()) {
            node.learn(address(endpoint, peer.addrs()));
        }
    };
    ports.into_iter().fold(
        Discoverer::new_interactive(SERVICE.into(), tag).with_callback(found).with_ip_class(IpClass::Auto),
        |discoverer, (port, ips)| discoverer.with_addrs(port, ips),
    )
}
