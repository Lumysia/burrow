use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, Relays, Saved, Settings};
use tokio::time::timeout;

fn local() -> Settings {
    Settings {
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
    }
}

fn entry(device: &Device, label: &str) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: label.into(), added: 0 }
}

fn introduce(nodes: &[&Arc<Node>]) {
    for a in nodes {
        for b in nodes {
            if !Arc::ptr_eq(a, b) {
                a.learn(b.addr());
            }
        }
    }
}

async fn until(what: &str, check: impl Fn() -> bool) {
    for _ in 0..100 {
        if check() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("{what} within 10 s");
}

#[tokio::test]
async fn a_request_reaches_every_device_and_an_answer_while_the_asker_is_away_lands_later() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let on_phone = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &local()).await.unwrap();
    let on_laptop = Node::start(&laptop, Saved::new(Some(list), Circle::default()), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list.clone()), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_laptop, &on_tablet]);
    on_laptop.catch_up().await;

    on_tablet.request(&on_phone.invite().unwrap(), "Haru".into()).await.unwrap();
    until("the laptop has the request the phone got", || !on_laptop.circle().requests().is_empty()).await;

    let saved = on_tablet.circle();
    on_tablet.close().await;
    timeout(Duration::from_secs(2), on_laptop.accept(haru.id(), "Sakura".into()))
        .await
        .expect("accepting does not wait for the asker")
        .expect("accepting succeeds while they are away");

    let back = Node::start(&tablet, Saved::new(Some(haru_list), saved), &local()).await.unwrap();
    introduce(&[&on_laptop, &back]);
    on_laptop.catch_up().await;
    let accepted = timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Accept { name })) = back.next_message().await {
                return name;
            }
        }
    })
    .await
    .expect("the answer reached haru once he was back");
    assert_eq!(accepted, "Sakura");
    assert!(back.circle().friend(&sakura.id()).is_some());
}
