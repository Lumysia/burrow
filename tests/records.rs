use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, RecordKey, Records, Relays, Settings};
use n0_mainline::Testnet;
use tokio::time::timeout;

async fn person(bootstrap: &[String]) -> (Identity, Arc<Node>) {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let settings = Settings { relays: Relays::None, dht: true, bootstrap: bootstrap.to_vec() };
    (identity, Node::start(&device, Some(list), Circle::new(), &settings).await.unwrap())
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
    let (sakura_id, sakura) = person(&testnet.bootstrap).await;
    let (haru_id, haru) = person(&testnet.bootstrap).await;
    let invite = haru.invite().unwrap();

    eventually(async || sakura.request(&invite, "Sakura".into()).await.ok()).await;
    let (_, request) = timeout(Duration::from_secs(20), haru.next_message()).await.unwrap().unwrap();
    assert_eq!(request, Message::Request { name: "Sakura".into() });
    haru.accept(sakura_id.id(), "Haru".into()).await.unwrap();
    let (_, accept) = timeout(Duration::from_secs(20), sakura.next_message()).await.unwrap().unwrap();
    assert_eq!(accept, Message::Accept { name: "Haru".into() });

    sakura.post(haru_id.id(), b"see you at eight").await.unwrap();
    let letters = haru.collect().await;
    assert_eq!(letters.len(), 1);
    assert_eq!((letters[0].0, letters[0].1.body.as_slice()), (sakura_id.id(), b"see you at eight".as_slice()));
    assert!(sakura.collect().await.is_empty(), "a letter is read by the friend it was left for");
}
