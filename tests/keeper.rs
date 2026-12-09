use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Node, Relays, Saved, Settings};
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

async fn two_devices() -> (Identity, Arc<Node>, Device, Arc<Node>) {
    let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let list = identity.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let keeper = Node::start(&phone, Saved::new(Some(list.clone()), Circle::new()), &local()).await.unwrap();
    let other = Node::start(&laptop, Saved::new(Some(list), Circle::new()), &local()).await.unwrap();
    keeper.learn(other.addr());
    other.learn(keeper.addr());
    (identity, keeper, laptop, other)
}

#[tokio::test]
async fn the_list_names_one_keeper_and_only_it_signs() {
    let (identity, keeper, _, other) = two_devices().await;
    assert!(keeper.is_keeper() && !other.is_keeper(), "the first device is the keeper");
    let renamed = other.own_list().unwrap().changed(&identity, |d| d[1].label = "mine".into());
    assert!(other.set_list(renamed).await.is_err(), "a device the list does not name as keeper does not sign, root or not");
    let without_me = keeper.own_list().unwrap().changed(&identity, |d| {
        d.remove(0);
    });
    let refused = keeper.set_list(without_me).await.unwrap_err().to_string();
    assert!(refused.contains("hand the keeper role"), "{refused}");
    assert_eq!(keeper.own_list().unwrap().version(), 1);
}

#[tokio::test]
async fn a_list_cannot_name_a_keeper_it_does_not_hold() {
    let (identity, phone, stranger) = (Identity::generate(), Device::generate(), Device::generate());
    let list = identity.list_kept_by(stranger.endpoint(), vec![entry(&phone, "Phone")]);
    assert!(list.verify().is_err());
    assert!(identity.list(Vec::new()).verify().is_err(), "a list without devices names no keeper");
}

#[tokio::test]
async fn a_removed_device_learns_it_and_its_sends_fail() {
    let (identity, keeper, laptop, other) = two_devices().await;
    let haru = Identity::generate();
    keeper.catch_up().await;
    let without = keeper.own_list().unwrap().changed(&identity, |d| d.retain(|e| e.device.endpoint != laptop.endpoint()));
    keeper.set_list(without.clone()).await.unwrap();
    for _ in 0..50 {
        if other.removed() {
            break;
        }
        timeout(Duration::from_secs(2), other.catch_up()).await.ok();
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(other.removed(), "the removed device took the list without it");
    assert_eq!(other.own_list(), Some(without));
    let error = other.send_direct(haru.id(), "still here?", None, Vec::new()).await.unwrap_err().to_string();
    assert_eq!(error, "this device was removed from its person's device list");
}
