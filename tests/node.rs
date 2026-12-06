use std::sync::Arc;

use burrow::{Avatar, Device, DeviceEntry, Identity, MAX_PICTURE, Message, Node, Presence, Relays, Settings, picture_hash};

fn local() -> Settings {
    Settings { relays: Relays::None, dht: false }
}

/// A person with one device, online.
async fn person() -> (Identity, Device, Arc<Node>) {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let node = Node::start(&device, Some(list), &local()).await.unwrap();
    (identity, device, node)
}

#[test]
fn a_relay_must_be_an_address() {
    let settings = Settings { relays: Relays::Own(vec!["not a url".into()]), dht: false };
    let started = tokio::runtime::Runtime::new().unwrap().block_on(Node::start(&Device::generate(), None, &settings));
    assert!(matches!(started, Err(burrow::Error::Relay(url)) if url == "not a url"));
}

#[tokio::test]
async fn friends_send_each_other_messages() {
    let (sakura_id, _, sakura) = person().await;
    let (haru_id, _, haru) = person().await;

    sakura.send(haru.addr(), &Message::Request { name: "Sakura".into() }).await.unwrap();
    assert_eq!(
        haru.next_message().await.map(|(p, m)| (p.person().unwrap(), m)),
        Some((sakura_id.id(), Message::Request { name: "Sakura".into() }))
    );

    haru.send(sakura.addr(), &Message::Accept { name: "Haru".into() }).await.unwrap();
    assert_eq!(
        sakura.next_message().await.map(|(p, m)| (p.person().unwrap(), m)),
        Some((haru_id.id(), Message::Accept { name: "Haru".into() }))
    );

    let playing = Message::Presence(Presence::Playing {
        title_id: 0x0100_0000_0000_1000,
        game: "Kart".into(),
        room: Some("nx2a-online://room/0100000000001000/K7P4-QX2M-9TDA".into()),
    });
    sakura.send(haru.addr(), &playing).await.unwrap();
    sakura.send(haru.addr(), &Message::Presence(Presence::Offline)).await.unwrap();
    assert_eq!(haru.next_message().await.map(|(p, m)| (p.person().unwrap(), m)), Some((sakura_id.id(), playing)));
    assert_eq!(
        haru.next_message().await.map(|(p, m)| (p.person().unwrap(), m)),
        Some((sakura_id.id(), Message::Presence(Presence::Offline)))
    );

    sakura.close().await;
    haru.close().await;
}

#[tokio::test]
async fn a_friend_asks_for_a_picture_and_gets_it() {
    let (sakura_id, _, sakura) = person().await;
    let (haru_id, _, haru) = person().await;
    let picture: Vec<u8> = (0..MAX_PICTURE).map(|i| (i % 251) as u8).collect();
    let hash = picture_hash(&picture);

    let profile = Message::Profile { name: "Sakura".into(), avatar: Avatar::Picture { hash: hash.clone() } };
    sakura.send(haru.addr(), &profile).await.unwrap();
    assert_eq!(haru.next_message().await.map(|(p, m)| (p.person().unwrap(), m)), Some((sakura_id.id(), profile)));

    haru.send(sakura.addr(), &Message::PictureAsk { hash: hash.clone() }).await.unwrap();
    assert_eq!(
        sakura.next_message().await.map(|(p, m)| (p.person().unwrap(), m)),
        Some((haru_id.id(), Message::PictureAsk { hash: hash.clone() }))
    );

    sakura.send(haru.addr(), &Message::Picture { hash: hash.clone(), bytes: picture.clone() }).await.unwrap();
    let Some((from, Message::Picture { hash: got, bytes })) = haru.next_message().await else { panic!("a picture") };
    assert_eq!((from.person(), &got), (Some(sakura_id.id()), &hash));
    assert_eq!(picture_hash(&bytes), got, "the picture is the one its hash names");

    sakura.close().await;
    haru.close().await;
}

#[tokio::test]
async fn a_device_without_a_person_is_refused() {
    let (_, _, haru) = person().await;
    let stranger = Node::start(&Device::generate(), None, &local()).await.unwrap();
    assert!(stranger.send(haru.addr(), &Message::Decline).await.is_err());
    stranger.close().await;
    haru.close().await;
}

#[tokio::test]
async fn a_removed_device_is_refused() {
    let (sakura_id, phone, sakura) = person().await;
    let (_, _, haru) = person().await;
    sakura.send(haru.addr(), &Message::Request { name: "Sakura".into() }).await.unwrap();
    haru.next_message().await.unwrap();

    let laptop = Device::generate();
    let entry = |device: &Device, label: &str| DeviceEntry { device: device.public(), label: label.into(), added: 0 };
    let old = sakura_id.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let laptop_node = Node::start(&laptop, Some(old.clone()), &local()).await.unwrap();
    laptop_node.send(haru.addr(), &Message::Decline).await.unwrap();
    haru.next_message().await.unwrap();

    let newer = old.changed(&sakura_id, |devices| devices.retain(|d| d.device.endpoint != laptop.endpoint()));
    sakura.close().await;
    let sakura = Node::start(&phone, Some(newer.clone()), &local()).await.unwrap();
    sakura.send(haru.addr(), &Message::Remove).await.unwrap();
    assert_eq!(haru.next_message().await.unwrap().1, Message::Remove);
    assert_eq!(haru.list(&sakura_id.id()), Some(newer));

    laptop_node.close().await;
    let laptop_again = Node::start(&laptop, Some(old), &local()).await.unwrap();
    assert!(laptop_again.send(haru.addr(), &Message::Decline).await.is_err(), "the newest list leaves it out");
    for node in [laptop_again, sakura, haru] {
        node.close().await;
    }
}
