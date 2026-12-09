use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, RecordKey, Records, Relays, Saved, Settings};
use n0_mainline::Testnet;
use tokio::time::timeout;

async fn person(bootstrap: &[String]) -> (Identity, Device, Arc<Node>) {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let settings = Settings {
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
    };
    let node = Node::start(&device, Saved::new(Some(list), Circle::new()), &settings).await.unwrap();
    (identity, device, node)
}

async fn eventually<T>(mut attempt: impl AsyncFnMut() -> Option<T>) -> T {
    for _ in 0..40 {
        if let Some(value) = attempt().await {
            return value;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    panic!("never found");
}

#[tokio::test]
async fn an_address_is_found_only_with_the_secret() {
    let testnet = Testnet::new(5).await.unwrap();
    let records = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let device = Device::generate();
    let addr = iroh::EndpointAddr::new(device.endpoint()).with_ip_addr("192.0.2.7:4433".parse().unwrap());
    records.publish_address(&[1; 32], &addr).await.unwrap();
    assert_eq!(records.find_address(&[1; 32], &device.endpoint()).await, Some(addr));
    assert_eq!(records.find_address(&[2; 32], &device.endpoint()).await, None);
}

#[tokio::test]
async fn a_room_is_found_by_its_topic_and_passphrase_only() {
    let testnet = Testnet::new(5).await.unwrap();
    let records = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let host = iroh::EndpointAddr::new(Device::generate().endpoint()).with_ip_addr("192.0.2.8:4433".parse().unwrap());
    records.open_room(&RecordKey::room("kart", "Blue Shell"), &host).await.unwrap();
    assert_eq!(records.find_room(&RecordKey::room("kart", "  blue   shell ")).await, Some(host));
    assert_eq!(records.find_room(&RecordKey::room("kart", "red shell")).await, None);
    assert_eq!(records.find_room(&RecordKey::room("golf", "blue shell")).await, None);
}

#[tokio::test]
async fn friends_find_each_other_and_leave_letters_through_the_dht() {
    let testnet = Testnet::new(5).await.unwrap();
    let (sakura_id, _, sakura) = person(&testnet.bootstrap).await;
    let (haru_id, haru_device, haru) = person(&testnet.bootstrap).await;
    let invite = haru.invite().unwrap();

    eventually(async || sakura.request(&invite, "Sakura".into()).await.ok()).await;
    let (_, request) = timeout(Duration::from_secs(20), haru.next_message()).await.unwrap().unwrap();
    assert_eq!(request, Message::Request { name: "Sakura".into() });
    haru.accept(sakura_id.id(), "Haru".into()).await.unwrap();
    let (_, accept) = timeout(Duration::from_secs(20), sakura.next_message()).await.unwrap().unwrap();
    assert_eq!(accept, Message::Accept { name: "Haru".into() });

    let saved = haru.circle();
    let list = haru.own_list();
    haru.close().await;
    sakura.post(haru_id.id(), b"see you at eight").await.unwrap();
    sakura.post(haru_id.id(), b"bring the cards").await.unwrap();

    let settings = Settings {
        relays: Relays::None,
        proxy: Default::default(),
        direct_too: false,
        dht: true,
        bootstrap: testnet.bootstrap.clone(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    };
    let haru = Node::start(&haru_device, Saved::new(list, saved), &settings).await.unwrap();
    let letters = haru.collect().await;
    let bodies: Vec<&[u8]> = letters.iter().map(|(_, _, l)| l.body.as_slice()).collect();
    assert_eq!(bodies, vec![b"see you at eight".as_slice(), b"bring the cards".as_slice()], "both letters of the day");
    assert!(letters.iter().all(|(from, _, _)| *from == sakura_id.id()));
    assert!(haru.collect().await.is_empty(), "a letter is shown once");
    let unkept = haru.saved();
    haru.close().await;
    let haru = Node::start(&haru_device, unkept, &settings).await.unwrap();
    let again = haru.collect().await;
    assert_eq!(again.len(), 2, "letters the app never confirmed come again after a restart");
    haru.confirm(&again.iter().map(|(_, id, _)| id.to_vec()).collect::<Vec<_>>()).await;
    let kept = haru.saved();
    haru.close().await;
    let haru = Node::start(&haru_device, kept, &settings).await.unwrap();
    assert!(haru.collect().await.is_empty(), "a confirmed letter is not shown again");
    assert!(sakura.collect().await.is_empty(), "a letter is read by the friend it was left for");
}

#[tokio::test]
async fn devices_started_cold_find_each_other_and_a_new_invite_is_found_at_once() {
    let testnet = Testnet::new(5).await.unwrap();
    let settings = Settings {
        relays: Relays::None,
        proxy: Default::default(),
        direct_too: false,
        dht: true,
        bootstrap: testnet.bootstrap.clone(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    };
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let entry = |device: &Device, label: &str| DeviceEntry { device: device.public(), label: label.into(), added: 0 };
    let both = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let circle = Circle::new();
    let on_phone = Node::start(&phone, Saved::new(Some(both.clone()), circle.clone()), &settings).await.unwrap();
    let target = burrow::PushTarget::Ntfy { url: "https://ntfy.example.org/phone-topic".into() };
    on_phone.set_push(vec![target.clone()]).await.unwrap();
    let on_laptop = Node::start(&laptop, Saved::new(Some(both), circle), &settings).await.unwrap();
    eventually(async || {
        on_laptop.catch_up().await;
        (on_laptop.circle().own_push.get(&phone.endpoint()) == Some(&vec![target.clone()])).then_some(())
    })
    .await;

    let (_, _, stranger) = person(&testnet.bootstrap).await;
    let invite = on_phone.invite().unwrap();
    timeout(Duration::from_secs(20), async {
        while stranger.request(&invite, "Kai".into()).await.is_err() {
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
    })
    .await
    .expect("the invite's record was published when it was made");
}
