use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, DeviceList, Identity, Node, Relays, Saved, Settings};
use tokio::time::timeout;

fn local() -> Settings {
    Settings {
        relays: Relays::None,
        proxy: None,
        dht: false,
        bootstrap: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
    }
}

fn entry(device: &Device, label: &str) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: label.into(), added: 0 }
}

async fn reaches(node: &Arc<Node>, list: &DeviceList) {
    timeout(Duration::from_secs(10), async {
        while node.own_list().as_ref() != Some(list) {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the other device follows the list");
}

#[tokio::test]
async fn my_other_devices_follow_the_keepers_list_changes() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let first = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let keeper = Node::start(&phone, Saved::new(Some(first.clone()), Circle::default()), &local()).await.unwrap();
    let other = Node::start(&laptop, Saved::new(Some(first.clone()), Circle::default()), &local()).await.unwrap();
    keeper.learn(other.addr());
    other.learn(keeper.addr());

    let second = first.changed(&sakura, |devices| devices[1].label = "Work laptop".into());
    keeper.set_list(second.clone()).await.unwrap();
    reaches(&other, &second).await;

    let saved = other.own_list();
    other.close().await;
    let third = second.changed(&sakura, |devices| devices[0].label = "Old phone".into());
    keeper.set_list(third.clone()).await.unwrap();
    let fourth = third.changed(&sakura, |devices| devices[0].label = "Phone".into());
    keeper.set_list(fourth.clone()).await.unwrap();

    let back = Node::start(&laptop, Saved::new(saved, Circle::default()), &local()).await.unwrap();
    back.learn(keeper.addr());
    keeper.learn(back.addr());
    back.catch_up().await;
    reaches(&back, &fourth).await;
    assert_eq!(back.history().last(), Some(&fourth));
}

#[tokio::test]
async fn a_removed_device_does_not_take_the_list_that_left_it_out() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let first = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let keeper = Node::start(&phone, Saved::new(Some(first.clone()), Circle::default()), &local()).await.unwrap();
    let other = Node::start(&laptop, Saved::new(Some(first.clone()), Circle::default()), &local()).await.unwrap();
    keeper.learn(other.addr());
    other.learn(keeper.addr());
    let without = first.changed(&sakura, |devices| devices.truncate(1));
    keeper.set_list(without).await.unwrap();
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(other.own_list(), Some(first));
}
