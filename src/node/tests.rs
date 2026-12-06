use std::{sync::Arc, time::Duration};

use super::*;
use crate::{Device, DeviceEntry, Identity, Relays, Saved};

fn local() -> Settings {
    Settings { relays: Relays::None, dht: false, bootstrap: Vec::new(), data: None, storage: None }
}

fn entry(device: &Device, label: &str) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: label.into(), added: 0 }
}

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !done() {
        assert!(tokio::time::Instant::now() < deadline, "timed out waiting: {what}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

async fn befriend(a: &Arc<Node>, b: &Arc<Node>, b_person: PersonId, a_person: PersonId) {
    a.learn(b.addr());
    b.learn(a.addr());
    a.request(&b.invite().unwrap(), "Sakura".into()).await.unwrap();
    b.next_message().await.unwrap();
    b.accept(a_person, "Haru".into()).await.unwrap();
    a.next_message().await.unwrap();
    assert!(a.circle().friend(&b_person).is_some());
}

#[tokio::test]
async fn removing_a_device_gives_every_friend_new_keys() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let both = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let on_phone = Node::start(&phone, Saved::new(Some(both.clone()), Circle::default()), &local()).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let keys = |node: &Node, person: &PersonId| node.circle().friend(person).map(|f| (f.pair, f.finding));
    until("both hold the same keys", || {
        keys(&on_phone, &haru.id()).map(|k| k.0) == keys(&on_tablet, &sakura.id()).map(|k| k.0)
            && keys(&on_tablet, &sakura.id()).and_then(|k| k.1) == Some(*on_phone.circle().finding())
    })
    .await;
    let (pair, finding) = (keys(&on_phone, &haru.id()).unwrap().0, *on_phone.circle().finding());

    on_phone.set_list(both.changed(&sakura, |d| d.truncate(1))).await.unwrap();
    until("haru took the new keys", || {
        let (mine, theirs) = (keys(&on_phone, &haru.id()).unwrap(), keys(&on_tablet, &sakura.id()).unwrap());
        mine.0 == theirs.0 && theirs.1 == Some(*on_phone.circle().finding())
    })
    .await;
    let now = keys(&on_phone, &haru.id()).unwrap().0;
    assert!(now.epoch > pair.epoch && now.secret != pair.secret);
    assert!(on_phone.circle().finding().epoch > finding.epoch && on_phone.circle().finding().secret != finding.secret);
}

#[tokio::test]
async fn a_friendship_made_on_one_device_reaches_the_others_and_so_does_its_end() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let on_phone = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &local()).await.unwrap();
    let on_laptop = Node::start(&laptop, Saved::new(Some(list), Circle::default()), &local()).await.unwrap();
    on_phone.learn(on_laptop.addr());
    on_laptop.learn(on_phone.addr());
    on_laptop.catch_up().await;
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;

    let pair = |node: &Node| node.circle().friend(&haru.id()).map(|f| f.pair);
    until("the laptop knows haru", || pair(&on_laptop).is_some() && pair(&on_laptop) == pair(&on_phone)).await;
    assert_eq!(on_laptop.circle().finding(), on_phone.circle().finding());

    on_phone.remove(haru.id()).await.unwrap();
    until("the laptop let haru go", || on_laptop.circle().friend(&haru.id()).is_none()).await;
    until("and took the new finding secret", || on_laptop.circle().finding() == on_phone.circle().finding()).await;
}
