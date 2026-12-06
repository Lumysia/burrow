use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, Relays, Settings};
use tokio::time::timeout;

fn local() -> Settings {
    Settings { relays: Relays::None, dht: false, bootstrap: Vec::new(), data: None, storage: None }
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

async fn direct(node: &Arc<Node>) -> (String, bool, String, Option<Vec<u8>>, Vec<u8>) {
    let found = timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Direct { id, with, mine, text, reply_to, .. })) = node.next_message().await {
                return (with, mine, text, reply_to, id);
            }
        }
    });
    found.await.expect("a direct message arrived")
}

async fn befriend(a: &Arc<Node>, b: &Arc<Node>, b_id: burrow::PersonId, a_id: burrow::PersonId) {
    a.request(&b.invite().unwrap(), "A".into()).await.unwrap();
    b.next_message().await.unwrap();
    b.accept(a_id, "B".into()).await.unwrap();
    a.next_message().await.unwrap();
    assert!(a.circle().friend(&b_id).is_some());
}

#[tokio::test]
async fn a_direct_message_reaches_the_friend_and_my_other_device_once() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let on_phone = Node::start(&phone, Some(list.clone()), Circle::default(), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Some(haru_list), Circle::default(), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let on_laptop = Node::start(&laptop, Some(list), on_phone.circle(), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet, &on_laptop]);

    let id = on_phone.send_direct(haru.id(), "hello", None, Vec::new()).await.unwrap();
    let (with, mine, text, _, got) = direct(&on_tablet).await;
    assert_eq!((with, mine, text.as_str(), got.as_slice()), (sakura.id().to_text(), false, "hello", id.as_slice()));
    let (with, mine, text, _, _) = direct(&on_laptop).await;
    assert_eq!((with, mine, text.as_str()), (haru.id().to_text(), true, "hello"));

    let answer = on_tablet.send_direct(sakura.id(), "hi", Some(id), Vec::new()).await.unwrap();
    let (_, mine, text, reply_to, got) = direct(&on_phone).await;
    assert_eq!((mine, text.as_str(), reply_to, got), (false, "hi", Some(id.to_vec()), answer.to_vec()));
    let none = timeout(Duration::from_millis(500), async {
        loop {
            if let Some((_, Message::Direct { .. })) = on_tablet.next_message().await {
                return;
            }
        }
    });
    assert!(none.await.is_err(), "no copy comes back to the sender");
}

#[tokio::test]
async fn a_direct_message_waits_for_a_friend_who_is_away() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let on_phone = Node::start(&phone, Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default(), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Some(haru_list.clone()), Circle::default(), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let saved = on_tablet.circle();
    on_tablet.close().await;

    on_phone.send_direct(haru.id(), "are you there", None, Vec::new()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let back = Node::start(&tablet, Some(haru_list), saved, &local()).await.unwrap();
    introduce(&[&on_phone, &back]);
    back.send(sakura.id(), &Message::Presence(burrow::Presence::Online)).await.unwrap();
    let (_, _, text, _, _) = direct(&back).await;
    assert_eq!(text, "are you there");
}
