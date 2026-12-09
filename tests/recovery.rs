use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Node, Relays, Saved, Settings};
use n0_mainline::Testnet;
use tokio::time::timeout;

fn settings(bootstrap: &[String]) -> Settings {
    Settings {
        relays: Relays::None,
        proxy: Default::default(),
        direct_too: false,
        dht: true,
        bootstrap: bootstrap.to_vec(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    }
}

fn entry(device: &Device, label: &str) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: label.into(), added: 0 }
}

async fn person(bootstrap: &[String]) -> (Identity, Arc<Node>) {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![entry(&device, "Phone")]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::new()), &settings(bootstrap)).await.unwrap();
    node.hold_recovery_key(&identity);
    (identity, node)
}

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    timeout(Duration::from_secs(60), async {
        while !done() {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("timed out: {what}"));
}

#[tokio::test]
async fn a_person_who_lost_every_device_recovers_and_friends_come_back() {
    let testnet = Testnet::new(5).await.unwrap();
    let (sakura, phone) = person(&testnet.bootstrap).await;
    let (haru, haru_node) = person(&testnet.bootstrap).await;
    phone.learn(haru_node.addr());
    haru_node.learn(phone.addr());
    haru_node.request(&phone.invite().unwrap(), "Haru".into()).await.unwrap();
    until("sakura has the request", || !phone.circle().requests().is_empty()).await;
    phone.accept(haru.id(), "Sakura".into()).await.unwrap();
    until("haru has sakura's recovery key", || haru_node.circle().friend(&sakura.id()).is_some_and(|f| f.has_recovery_key())).await;
    phone.close().await;

    let phrase = sakura.recovery_phrase();
    let old = Identity::from_recovery_phrase(&phrase).unwrap();
    let (fresh, device) = (Identity::generate(), Device::generate());
    let saved = burrow::recovered(&old, &fresh, entry(&device, "New phone"));
    let recovered = Node::start(&device, saved, &settings(&testnet.bootstrap)).await.unwrap();
    assert!(recovered.recovering() && recovered.is_keeper());
    tokio::time::sleep(Duration::from_secs(2)).await;

    timeout(Duration::from_secs(60), haru_node.catch_up()).await.unwrap();
    until("haru followed the rollover", || haru_node.circle().friend(&fresh.id()).is_some()).await;
    assert!(haru_node.circle().friend(&sakura.id()).is_none(), "the old identity is gone");
    until("the recovered person sees haru asking, by name", || {
        recovered.circle().requests().iter().any(|(p, name)| *p == haru.id() && name == "Haru")
    })
    .await;

    recovered.accept(haru.id(), "Sakura".into()).await.unwrap();
    until("both have keys again", || haru_node.pair_with(&fresh.id()).is_some() && recovered.pair_with(&haru.id()).is_some()).await;
    assert_eq!(haru_node.pair_with(&fresh.id()), recovered.pair_with(&haru.id()));
}
