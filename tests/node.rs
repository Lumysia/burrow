use burrow::{Avatar, Identity, MAX_PICTURE, Message, Node, Presence, Relays, Settings, friend_code, picture_hash, read_invite};

fn local() -> Settings {
    Settings { relays: Relays::None, dht: false }
}

#[test]
fn an_identity_survives_its_bytes() {
    let player = Identity::generate();
    let again = Identity::from_bytes(&player.to_bytes());
    assert_eq!(again.id(), player.id());
    assert_eq!(again.friend_code(), player.friend_code());
}

#[test]
fn a_friend_code_is_twelve_digits_in_three_groups() {
    let code = Identity::generate().friend_code();
    let groups: Vec<_> = code.split('-').collect();
    assert_eq!(groups.len(), 3, "{code}");
    assert!(groups.iter().all(|g| g.len() == 4 && g.bytes().all(|b| b.is_ascii_digit())), "{code}");
}

#[test]
fn an_invite_gives_back_the_key() {
    let player = Identity::generate();
    assert_eq!(read_invite(&player.invite()), Some(player.id()));
    assert_eq!(read_invite(&format!("  {}\n", player.invite())), Some(player.id()));
    assert_eq!(read_invite("nx2a-online://friend/not-a-key"), None);
    assert_eq!(read_invite(&player.id().to_z32()), None);
    assert_eq!(friend_code(&player.id()), player.friend_code());
}

#[test]
fn a_relay_must_be_an_address() {
    let settings = Settings { relays: Relays::Own(vec!["not a url".into()]), dht: false };
    let started = tokio::runtime::Runtime::new().unwrap().block_on(Node::start(&Identity::generate(), &settings));
    assert!(matches!(started, Err(burrow::Error::Relay(url)) if url == "not a url"));
}

#[tokio::test]
async fn friends_send_each_other_messages() {
    let (sakura_id, haru_id) = (Identity::generate(), Identity::generate());
    let sakura = Node::start(&sakura_id, &local()).await.unwrap();
    let haru = Node::start(&haru_id, &local()).await.unwrap();

    sakura.send(haru.addr(), &Message::Request { name: "Sakura".into() }).await.unwrap();
    assert_eq!(haru.next_message().await, Some((sakura.id(), Message::Request { name: "Sakura".into() })));

    haru.send(sakura.addr(), &Message::Accept { name: "Haru".into() }).await.unwrap();
    assert_eq!(sakura.next_message().await, Some((haru.id(), Message::Accept { name: "Haru".into() })));

    let playing = Message::Presence(Presence::Playing {
        title_id: 0x0100_0000_0000_1000,
        game: "Kart".into(),
        room: Some("nx2a-online://room/0100000000001000/K7P4-QX2M-9TDA".into()),
    });
    sakura.send(haru.addr(), &playing).await.unwrap();
    sakura.send(haru.addr(), &Message::Presence(Presence::Offline)).await.unwrap();
    assert_eq!(haru.next_message().await, Some((sakura.id(), playing)));
    assert_eq!(haru.next_message().await, Some((sakura.id(), Message::Presence(Presence::Offline))));

    sakura.close().await;
    haru.close().await;
}

#[tokio::test]
async fn a_friend_asks_for_a_picture_and_gets_it() {
    let (sakura_id, haru_id) = (Identity::generate(), Identity::generate());
    let sakura = Node::start(&sakura_id, &local()).await.unwrap();
    let haru = Node::start(&haru_id, &local()).await.unwrap();
    let picture: Vec<u8> = (0..MAX_PICTURE).map(|i| (i % 251) as u8).collect();
    let hash = picture_hash(&picture);

    let profile = Message::Profile { name: "Sakura".into(), avatar: Avatar::Picture { hash: hash.clone() } };
    sakura.send(haru.addr(), &profile).await.unwrap();
    assert_eq!(haru.next_message().await, Some((sakura.id(), profile)));

    haru.send(sakura.addr(), &Message::PictureAsk { hash: hash.clone() }).await.unwrap();
    assert_eq!(sakura.next_message().await, Some((haru.id(), Message::PictureAsk { hash: hash.clone() })));

    sakura.send(haru.addr(), &Message::Picture { hash: hash.clone(), bytes: picture.clone() }).await.unwrap();
    let Some((from, Message::Picture { hash: got, bytes })) = haru.next_message().await else { panic!("a picture") };
    assert_eq!((from, &got), (sakura.id(), &hash));
    assert_eq!(picture_hash(&bytes), got, "the picture is the one its hash names");

    sakura.close().await;
    haru.close().await;
}
