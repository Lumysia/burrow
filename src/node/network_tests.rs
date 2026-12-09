use std::time::Duration;

use iroh_relay::server::{RelayConfig as ServerRelay, RelayUrls, Server, ServerConfig};
use nostr_sdk::local_relay::LocalRelay;

use super::*;
use crate::{Device, DeviceEntry, Identity, RecordKey, Saved};

async fn relay() -> (Server, String) {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/", listener.local_addr().unwrap());
    let mut relay = ServerRelay::from_http_listener(listener).unwrap();
    relay.relay_urls = Some(RelayUrls::new([url.parse().unwrap()]).unwrap());
    let mut config = ServerConfig::default();
    config.relay = Some(relay);
    (Server::spawn(config).await.unwrap(), url)
}

async fn board() -> (LocalRelay, String) {
    let nostr = LocalRelay::new();
    nostr.run().await.unwrap();
    let url = nostr.url().await.to_string();
    (nostr, url)
}

fn nostr(url: &str) -> Records {
    Records::on_nostr(&[url.to_string()], Default::default()).unwrap()
}

fn pkarr(url: &str) -> Records {
    Records::on(vec![Box::new(crate::board::Pkarr::new(&[url.to_string()], Default::default()).unwrap())])
}

async fn seen_on(reader: Records, board: &str, key: &RecordKey) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while reader.read(key).await.is_none() {
        assert!(tokio::time::Instant::now() < deadline, "the card is on {board}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn relays_and_boards_change_on_a_running_node_and_probes_say_what_answers() {
    let ((_a, a), (_b, b), (_n1, n1), (_n2, n2)) = (relay().await, relay().await, board().await, board().await);
    let (p1, p2) = (crate::board::local_pkarr_relay().await, crate::board::local_pkarr_relay().await);
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let settings = Settings {
        relays: Relays::Own(vec![a.clone()]),
        dht: false,
        pkarr: vec![p1.url.clone()],
        nostr: vec![n1.clone()],
        lan: false,
        ..Settings::default()
    };
    let node = Node::start(&device, Saved::new(Some(list), Circle::default()), &settings).await.unwrap();
    node.set_own_profile("Ada".into(), None).unwrap();

    assert!(node.probe_relay(&b).await.reached);
    assert!(!node.probe_relay("not a url").await.reached);
    assert!(!node.probe_relay("http://127.0.0.1:9/").await.reached);
    assert!(node.probe_board(&n2).await.reached);
    assert!(!node.probe_board("ws://127.0.0.1:9").await.reached);
    assert!(node.probe_pkarr_relay(&p2.url).await.reached);
    assert!(!node.probe_pkarr_relay("http://127.0.0.1:9/").await.reached);
    let answering: Vec<String> = node.diagnose().await.boards.into_iter().filter(|probe| probe.reached).map(|probe| probe.target).collect();
    let normal = |url: &str| url::Url::parse(url).unwrap().to_string();
    assert_eq!(answering, vec![normal(&n1), normal(&p1.url)]);

    let key = RecordKey::code(&identity.id().code(), crate::now() / crate::PERIOD);
    seen_on(nostr(&n1), &n1, &key).await;
    seen_on(pkarr(&p1.url), &p1.url, &key).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    node.set_network(Relays::Own(vec![a.clone()]), vec![n2.clone()], vec![p2.url.clone()]).await.unwrap();
    seen_on(nostr(&n2), &n2, &key).await;
    seen_on(pkarr(&p2.url), &p2.url, &key).await;
    node.set_network(Relays::Own(vec![b.clone()]), vec![n2.clone()], vec![p2.url.clone()]).await.unwrap();
    let urls: Vec<String> = node.relays().urls::<Vec<RelayUrl>>().iter().map(ToString::to_string).collect();
    assert_eq!(urls, vec![b.clone()]);
    assert_eq!((node.settings().nostr, node.settings().pkarr), (vec![n2.clone()], vec![p2.url.clone()]));

    assert!(node.set_network(Relays::Own(vec!["no".into()]), Vec::new(), Vec::new()).await.is_err());
    assert!(node.set_network(Relays::Own(vec![b.clone()]), Vec::new(), vec!["wss://not.pkarr".into()]).await.is_err());
    node.close().await;
}
