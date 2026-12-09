use std::time::Duration;

use iroh_relay::server::{RelayConfig as ServerRelay, RelayUrls, Server, ServerConfig};

use super::*;
use crate::{Device, DeviceEntry, Identity, Saved};

async fn relay() -> (Server, String) {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/", listener.local_addr().unwrap());
    let mut relay = ServerRelay::from_http_listener(listener).unwrap();
    relay.relay_urls = Some(RelayUrls::new([url.parse().unwrap()]).unwrap());
    let mut config = ServerConfig::default();
    config.relay = Some(relay);
    (Server::spawn(config).await.unwrap(), url)
}

fn settings(relays: Vec<String>) -> Settings {
    Settings {
        relays: Relays::Own(relays),
        proxy: Default::default(),
        direct_too: false,
        dht: false,
        bootstrap: Vec::new(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    }
}

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    while !done() {
        assert!(tokio::time::Instant::now() < deadline, "timed out waiting: {what}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn homed(node: &Node, url: &str) -> bool {
    node.addr().relay_urls().any(|u| u.to_string() == url)
}

#[tokio::test]
async fn a_device_homes_on_the_relay_its_friends_reach_and_falls_back_when_it_stops() {
    let (_near, near) = relay().await;
    let (shared_relay, shared) = relay().await;
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let entry = |d: &Device| DeviceEntry { device: d.public(), label: "Phone".into(), added: 0 };
    let a = Node::start(
        &phone,
        Saved::new(Some(sakura.list(vec![entry(&phone)])), Circle::default()),
        &settings(vec![near.clone(), shared.clone()]),
    )
    .await
    .unwrap();
    let b = Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet)])), Circle::default()), &settings(vec![shared.clone()]))
        .await
        .unwrap();
    until("homes", || a.addr().relay_urls().next().is_some() && b.addr().relay_urls().next().is_some()).await;
    a.learn(b.addr());
    b.learn(a.addr());
    a.request(&b.invite().unwrap(), "Sakura".into()).await.unwrap();
    b.next_message().await.unwrap();
    b.accept(sakura.id(), "Haru".into()).await.unwrap();
    a.next_message().await.unwrap();
    b.reconnect();
    let shared_url: RelayUrl = shared.parse().unwrap();
    until("the friend's relay is chosen", || a.shared.home.lock().unwrap().pinned.as_ref() == Some(&shared_url)).await;
    until("and becomes home", || homed(&a, &shared)).await;

    shared_relay.shutdown().await.unwrap();
    until("let go once it stops answering", || a.shared.home.lock().unwrap().pinned.is_none()).await;
    until("the other relay is home again", || homed(&a, &near)).await;
    a.close().await;
    b.close().await;
}
