use std::{sync::Arc, time::Duration};

use super::*;
use crate::circle::recovery::Announce;
use crate::{Device, Identity, Relays, Saved};

fn dht(bootstrap: &[String]) -> Settings {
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

async fn person(bootstrap: &[String]) -> (Identity, Arc<Node>) {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::new()), &dht(bootstrap)).await.unwrap();
    node.hold_recovery_key(&identity);
    (identity, node)
}

#[tokio::test]
async fn a_record_that_points_to_someone_else_gives_them_nothing() {
    let testnet = n0_mainline::Testnet::new(5).await.unwrap();
    let (sakura, phone) = person(&testnet.bootstrap).await;
    let (haru, haru_node) = person(&testnet.bootstrap).await;
    phone.learn(haru_node.addr());
    haru_node.learn(phone.addr());
    haru_node.request(&phone.invite().unwrap(), "Haru".into()).await.unwrap();
    tokio::time::timeout(Duration::from_secs(20), async {
        while phone.circle().requests().is_empty() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .unwrap();
    phone.accept(haru.id(), "Sakura".into()).await.unwrap();
    tokio::time::timeout(Duration::from_secs(20), async {
        while !haru_node.circle().friend(&sakura.id()).is_some_and(|f| f.has_recovery_key()) {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .unwrap();
    phone.close().await;

    let (own_old, own_new, device) = (Identity::generate(), Identity::generate(), Device::generate());
    let entry = DeviceEntry { device: device.public(), label: "Not Sakura".into(), added: 0 };
    let mut saved = recovery::recovered(&own_old, &own_new, entry);
    let recovering = saved.circle.recovering.clone().unwrap();
    let digest = recovery::rollover_digest(&recovering.statement, &recovering.list);
    saved.circle.announcing = vec![Announce { secret: sakura.recovery_secret(), to: own_new.id(), rollover: digest, until: now() + 3600 }];
    let attacker = Node::start(&device, saved, &dht(&testnet.bootstrap)).await.unwrap();
    attacker.announce_recoveries().await;

    tokio::time::timeout(Duration::from_secs(60), haru_node.catch_up()).await.unwrap();
    let circle = haru_node.circle();
    assert!(circle.friend(&sakura.id()).is_some(), "haru did not follow a rollover that is not sakura's");
    assert!(circle.friend(&own_new.id()).is_none() && !circle.has_asked(&own_new.id()), "and asked nothing");
    assert!(attacker.circle().requests().is_empty(), "the attacker got no request");
    assert!(!attacker.shared.strangers.read().expect("strangers").contains_key(&haru.id()), "nor haru's device list");
}
