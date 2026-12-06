use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, Relays, Settings};
use tokio::time::timeout;

fn local() -> Settings {
    Settings { relays: Relays::None, dht: false, bootstrap: Vec::new(), data: None }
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

#[tokio::test]
async fn an_attachment_is_fetched_from_the_sender_and_opens() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let on_phone = Node::start(&phone, Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default(), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default(), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;

    let photo: Vec<u8> = (0..200_000u32).map(|i| (i % 253) as u8).collect();
    let attachment = on_phone.attach(&photo, "beach.jpg".into(), "image/jpeg".into()).await.unwrap();
    on_phone.send_direct(haru.id(), "look", None, vec![attachment.clone()]).await.unwrap();
    let got = timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Direct { attachments, .. })) = on_tablet.next_message().await {
                return attachments;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(got, vec![attachment.clone()]);
    let bytes = timeout(Duration::from_secs(20), on_tablet.fetch_attachment(sakura.id(), &got[0])).await.unwrap().unwrap();
    assert_eq!(bytes, photo);
    assert_eq!(on_tablet.fetch_attachment(sakura.id(), &got[0]).await.unwrap(), photo, "the second time it is local");

    let (stranger, laptop) = (Identity::generate(), Device::generate());
    let on_laptop = Node::start(&laptop, Some(stranger.list(vec![entry(&laptop, "Laptop")])), Circle::default(), &local()).await.unwrap();
    introduce(&[&on_phone, &on_laptop]);
    assert!(on_laptop.fetch_attachment(sakura.id(), &attachment).await.is_err(), "a stranger is not a friend");
}

#[tokio::test]
async fn attachments_stay_in_the_data_folder_across_a_restart() {
    let folder = std::env::temp_dir().join(format!("burrow-test-{}", std::process::id()));
    let settings = Settings { data: Some(folder.clone()), ..local() };
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone")]);
    let node = Node::start(&phone, Some(list.clone()), Circle::default(), &settings).await.unwrap();
    let attachment = node.attach(b"kept", "note.txt".into(), "text/plain".into()).await.unwrap();
    node.close().await;
    drop(node);
    tokio::time::sleep(Duration::from_millis(200)).await;
    let again = Node::start(&phone, Some(list), Circle::default(), &settings).await.unwrap();
    assert_eq!(again.fetch_attachment(sakura.id(), &attachment).await.unwrap(), b"kept");
    again.close().await;
    let _ = std::fs::remove_dir_all(folder);
}
