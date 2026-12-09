use std::time::Duration;

use super::*;
use crate::{Device, DeviceEntry, Identity, Saved};

fn entry(device: &Device) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }
}

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while !done() {
        assert!(tokio::time::Instant::now() < deadline, "timed out waiting: {what}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn both(a: &Node, b: &Node) -> bool {
    a.connected(&b.id()) && b.connected(&a.id())
}

#[tokio::test]
async fn idle_friends_link_again_after_a_restart_and_after_a_dropped_link() {
    let relay = nostr_sdk::local_relay::LocalRelay::new();
    relay.run().await.unwrap();
    let settings = Settings {
        relays: Relays::None,
        proxy: Default::default(),
        direct_too: false,
        dht: false,
        bootstrap: Vec::new(),
        pkarr: Vec::new(),
        nostr: vec![relay.url().await.to_string()],
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    };
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let a = Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone)])), Circle::default()), &settings).await.unwrap();
    let b = Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet)])), Circle::default()), &settings).await.unwrap();
    a.learn(b.addr());
    b.learn(a.addr());
    a.request(&b.invite().unwrap(), "Sakura".into()).await.unwrap();
    b.next_message().await.unwrap();
    b.accept(sakura.id(), "Haru".into()).await.unwrap();
    a.next_message().await.unwrap();
    until("friends linked", || both(&a, &b)).await;

    let saved = b.saved();
    b.close().await;
    drop(b);
    until("a stopped friend is no longer linked", || !a.connected(&tablet.endpoint())).await;
    let b = Node::start(&tablet, saved, &settings).await.unwrap();
    until("a restarted friend links again with nothing sent", || both(&a, &b)).await;

    let link = a.cached(&b.id(), None).await.expect("a link to the friend");
    a.forget(&b.id(), &link).await;
    until("a dropped link comes back with nothing sent", || both(&a, &b)).await;
    a.close().await;
    b.close().await;
}

#[tokio::test]
async fn an_old_address_heard_for_a_friend_does_not_drop_a_working_session() {
    let settings = Settings {
        relays: Relays::None,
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
    };
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let a = Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone)])), Circle::default()), &settings).await.unwrap();
    let b = Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet)])), Circle::default()), &settings).await.unwrap();
    a.learn(b.addr());
    b.learn(a.addr());
    a.request(&b.invite().unwrap(), "Sakura".into()).await.unwrap();
    b.next_message().await.unwrap();
    b.accept(sakura.id(), "Haru".into()).await.unwrap();
    a.next_message().await.unwrap();
    until("friends linked", || both(&a, &b)).await;
    let working = a.cached(&b.id(), None).await.expect("a session");

    let stale: std::net::SocketAddr = "192.0.2.7:4100".parse().unwrap();
    a.learn(EndpointAddr::from_parts(b.id(), [iroh::TransportAddr::Ip(stale)]));
    tokio::time::sleep(Duration::from_secs(3)).await;
    let now = a.cached(&b.id(), None).await.expect("still a session");
    assert!(Arc::ptr_eq(&working, &now) && working.connection().close_reason().is_none(), "the working session stays");
    a.close().await;
    b.close().await;
}

#[tokio::test]
async fn friends_learn_each_others_receive_keys_and_messages_use_them() {
    let settings = Settings {
        relays: Relays::None,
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
    };
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let a = Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone)])), Circle::default()), &settings).await.unwrap();
    let b = Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet)])), Circle::default()), &settings).await.unwrap();
    a.learn(b.addr());
    b.learn(a.addr());
    a.request(&b.invite().unwrap(), "Sakura".into()).await.unwrap();
    b.next_message().await.unwrap();
    b.accept(sakura.id(), "Haru".into()).await.unwrap();
    a.next_message().await.unwrap();
    until("a knows the tablet's receive key", || a.circle().receive.sealing_to(&tablet.public(), now()).kem != tablet.public().kem).await;
    a.send_direct(haru.id(), "sealed to this week's key", None, Vec::new()).await.unwrap();
    let got = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Direct { text, .. })) = b.next_message().await {
                return text;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(got, "sealed to this week's key");
    a.close().await;
    b.close().await;
}
