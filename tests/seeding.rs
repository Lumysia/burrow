use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, PersonId, Presence, Relays, Saved, Settings};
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

struct Person {
    identity: Identity,
    device: Device,
    node: Arc<Node>,
}

impl Person {
    fn id(&self) -> PersonId {
        self.identity.id()
    }
}

async fn person() -> Person {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::default()), &local()).await.unwrap();
    Person { identity, device, node }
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

async fn befriend(a: &Person, b: &Person) {
    a.node.request(&b.node.invite().unwrap(), "A".into()).await.unwrap();
    b.node.next_message().await.unwrap();
    b.node.accept(a.id(), "B".into()).await.unwrap();
    a.node.next_message().await.unwrap();
}

#[tokio::test]
async fn a_mutual_friend_holds_a_message_and_its_attachment_for_a_friend_who_is_away() {
    let (sakura, haru, kai) = (person().await, person().await, person().await);
    introduce(&[&sakura.node, &haru.node, &kai.node]);
    befriend(&sakura, &haru).await;
    befriend(&sakura, &kai).await;
    befriend(&haru, &kai).await;
    let saved = haru.node.circle();
    let list = haru.node.own_list();
    haru.node.close().await;

    let photo = vec![7u8; 300_000];
    let attachment = sakura.node.attach(photo.clone(), "p.jpg".into(), "image/jpeg".into()).await.unwrap();
    sakura.node.send_direct(haru.id(), "while you were out", None, vec![attachment.clone()]).await.unwrap();
    timeout(Duration::from_secs(30), async {
        while kai.node.storage_used().await.unwrap() < 300_000 {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("kai holds the item and its attachment");
    sakura.node.close().await;

    let back = Node::start(&haru.device, Saved::new(list, saved), &local()).await.unwrap();
    introduce(&[&back, &kai.node]);
    back.send(kai.id(), &Message::Presence(Presence::Online)).await.unwrap();
    let got = timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Direct { text, attachments, with, .. })) = back.next_message().await {
                return (text, attachments, with);
            }
        }
    })
    .await
    .expect("the message came from kai");
    assert_eq!((got.0.as_str(), got.2), ("while you were out", sakura.id().to_text()));
    let bytes = timeout(Duration::from_secs(30), back.fetch_attachment(sakura.id(), &got.1[0])).await.unwrap().unwrap();
    assert_eq!(bytes, photo, "the attachment came from kai too");
    let _ = &haru.identity;
}

#[tokio::test]
async fn nobody_holds_anything_when_the_friend_got_it() {
    let (sakura, haru, kai) = (person().await, person().await, person().await);
    introduce(&[&sakura.node, &haru.node, &kai.node]);
    befriend(&sakura, &haru).await;
    befriend(&sakura, &kai).await;
    let stored = kai.node.storage_used().await.unwrap();
    sakura.node.send_direct(haru.id(), "here", None, Vec::new()).await.unwrap();
    timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Direct { .. })) = haru.node.next_message().await {
                return;
            }
        }
    })
    .await
    .unwrap();
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(kai.node.storage_used().await.unwrap(), stored, "kai was not asked to hold it");
}
