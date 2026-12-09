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

async fn direct(node: &Arc<Node>) -> (String, bool, String, Option<Vec<u8>>, Vec<u8>) {
    let found = timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Direct { id, with, mine, text, reply_to, .. })) = node.next_message().await {
                node.confirm(std::slice::from_ref(&id)).await;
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
    let on_phone = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let on_laptop = Node::start(&laptop, Saved::new(Some(list), on_phone.circle()), &local()).await.unwrap();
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
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list.clone()), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let saved = on_tablet.circle();
    on_tablet.close().await;

    on_phone.send_direct(haru.id(), "are you there", None, Vec::new()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let back = Node::start(&tablet, Saved::new(Some(haru_list), saved), &local()).await.unwrap();
    introduce(&[&on_phone, &back]);
    back.send(sakura.id(), &Message::Presence(burrow::Presence::Online)).await.unwrap();
    let (_, _, text, _, _) = direct(&back).await;
    assert_eq!(text, "are you there");
}

#[tokio::test]
async fn learning_where_an_away_friend_is_now_delivers_what_waited() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list.clone()), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let saved = on_tablet.circle();
    on_tablet.close().await;

    on_phone.send_direct(haru.id(), "you were away", None, Vec::new()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let back = Node::start(&tablet, Saved::new(Some(haru_list), saved), &local()).await.unwrap();
    on_phone.learn(back.addr());
    let (_, _, text, _, _) = direct(&back).await;
    assert_eq!(text, "you were away", "the new address alone made the phone hand it over");
}

#[tokio::test]
async fn friends_learn_where_to_wake_a_device_and_catching_up_pulls_what_waited() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list.clone()), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;

    let target = burrow::PushTarget::Ntfy { url: "https://ntfy.example.org/a-long-random-topic".into() };
    assert!(on_tablet.set_push(vec![burrow::PushTarget::Webhook { url: "http://10.0.0.1/".into() }]).await.is_err());
    on_tablet.set_push(vec![target.clone()]).await.unwrap();
    timeout(Duration::from_secs(5), async {
        while on_phone.circle().friend(&haru.id()).is_none_or(|f| f.push.get(&tablet.endpoint()) != Some(&vec![target.clone()])) {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("sakura knows where to wake haru's tablet");

    let saved = on_tablet.circle();
    on_tablet.close().await;
    on_phone.send_direct(haru.id(), "wake up", None, Vec::new()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let back = Node::start(&tablet, Saved::new(Some(haru_list), saved), &local()).await.unwrap();
    introduce(&[&on_phone, &back]);
    back.catch_up().await;
    let (_, _, text, _, _) = direct(&back).await;
    assert_eq!(text, "wake up");
}

#[tokio::test]
async fn my_own_devices_learn_where_to_wake_each_other() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let on_phone = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &local()).await.unwrap();
    let on_laptop = Node::start(&laptop, Saved::new(Some(list), on_phone.circle()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_laptop]);
    let target = burrow::PushTarget::UnifiedPush { url: "https://up.example.org/laptop-topic".into() };
    on_laptop.set_push(vec![target.clone()]).await.unwrap();
    on_phone.catch_up().await;
    timeout(Duration::from_secs(5), async {
        while on_phone.circle().own_push.get(&laptop.endpoint()) != Some(&vec![target.clone()]) {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("my phone knows where to wake my laptop");
    on_laptop.set_push(Vec::new()).await.unwrap();
    timeout(Duration::from_secs(5), async {
        while on_phone.circle().own_push.contains_key(&laptop.endpoint()) {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("and forgets it when the laptop stops asking");
}

#[tokio::test]
async fn my_other_device_delivers_what_my_phone_could_not() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let on_phone = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list.clone()), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let on_laptop = Node::start(&laptop, Saved::new(Some(list), on_phone.circle()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_laptop]);
    let saved = on_tablet.circle();
    on_tablet.close().await;

    let note = on_phone.attach(vec![5; 70_000], "n".into(), "x".into()).await.unwrap();
    on_phone.send_direct(haru.id(), "from my phone", None, vec![note.clone()]).await.unwrap();
    let (_, mine, _, _, _) = direct(&on_laptop).await;
    assert!(mine);
    on_laptop.fetch_attachment(sakura.id(), &note).await.unwrap();
    on_phone.close().await;

    let back = Node::start(&tablet, Saved::new(Some(haru_list), saved), &local()).await.unwrap();
    introduce(&[&on_laptop, &back]);
    back.catch_up().await;
    let (with, _, text, _, _) = direct(&back).await;
    assert_eq!((with, text.as_str()), (sakura.id().to_text(), "from my phone"));
    assert_eq!(back.fetch_attachment(sakura.id(), &note).await.unwrap(), vec![5; 70_000], "the laptop had the attachment too");
}

#[tokio::test]
async fn an_item_stays_queued_until_the_friend_says_it_took_it() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list.clone()), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let saved = on_tablet.circle();
    on_tablet.close().await;
    let empty = Node::start(&tablet, Saved::new(Some(haru_list.clone()), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &empty]);
    let id = on_phone.send_direct(haru.id(), "did you get it", None, Vec::new()).await.unwrap();
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(!on_phone.taken_by(&haru.id(), &id), "not taken, so still queued");
    empty.close().await;

    let back = Node::start(&tablet, Saved::new(Some(haru_list), saved), &local()).await.unwrap();
    introduce(&[&on_phone, &back]);
    back.catch_up().await;
    let (_, _, text, _, _) = direct(&back).await;
    assert_eq!(text, "did you get it");
    timeout(Duration::from_secs(5), async {
        while !on_phone.taken_by(&haru.id(), &id) {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("taken, so no longer queued");
}
