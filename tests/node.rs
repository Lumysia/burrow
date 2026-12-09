use std::{sync::Arc, time::Duration};

use burrow::{
    Circle, Device, DeviceEntry, DeviceList, Identity, Invite, MAX_PICTURE, Message, Node, PersonId, Presence, Relays, Saved, Settings,
    picture_hash,
};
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

struct Person {
    identity: Identity,
    device: Device,
    node: Arc<Node>,
}

async fn person() -> Person {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![entry(&device, "Phone")]);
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

async fn next(node: &Node) -> (Option<PersonId>, Message) {
    let (peer, message) = timeout(Duration::from_secs(10), node.next_message()).await.expect("a message").expect("open");
    (peer.person(), message)
}

async fn befriend(a: &Person, b: &Person) {
    introduce(&[&a.node, &b.node]);
    a.node.request(&b.node.invite().unwrap(), "Sakura".into()).await.unwrap();
    assert_eq!(next(&b.node).await, (Some(a.identity.id()), Message::Request { name: "Sakura".into() }));
    b.node.accept(a.identity.id(), "Haru".into()).await.unwrap();
    assert_eq!(next(&a.node).await, (Some(b.identity.id()), Message::Accept { name: "Haru".into() }));
}

#[test]
fn a_relay_must_be_an_address() {
    let settings = Settings {
        relays: Relays::Own(vec!["not a url".into()]),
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
    };
    let started =
        tokio::runtime::Runtime::new().unwrap().block_on(Node::start(&Device::generate(), Saved::new(None, Circle::default()), &settings));
    assert!(matches!(started, Err(burrow::Error::Relay(url)) if url == "not a url"));
}

#[tokio::test]
async fn friends_talk_and_strangers_are_not_heard() {
    let (sakura, haru, stranger) = (person().await, person().await, person().await);
    befriend(&sakura, &haru).await;
    assert_eq!(sakura.node.circle().friend(&haru.identity.id()).map(|f| f.name.clone()), Some("Haru".into()));
    assert_eq!(haru.node.circle().friend(&sakura.identity.id()).map(|f| f.name.clone()), Some("Sakura".into()));

    let active = Message::Presence(Presence::Active { activity: b"kart night".to_vec(), room: None });
    sakura.node.send(haru.identity.id(), &active).await.unwrap();
    assert_eq!(next(&haru.node).await, (Some(sakura.identity.id()), active));

    introduce(&[&stranger.node, &haru.node]);
    assert!(stranger.node.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.is_err(), "not a friend of theirs");
    assert!(sakura.node.send(haru.identity.id(), &Message::Remove).await.is_err(), "friendship has its own calls");

    sakura.node.send(haru.identity.id(), &Message::Presence(Presence::Offline)).await.unwrap();
    assert_eq!(next(&haru.node).await.1, Message::Presence(Presence::Offline));
}

#[tokio::test]
async fn a_request_goes_only_to_the_person_asked_for() {
    let (sakura, haru, other) = (person().await, person().await, person().await);
    introduce(&[&sakura.node, &haru.node]);
    let wrong = Invite::read(&haru.node.invite().unwrap().link("t").replace(&haru.identity.id().to_text(), &other.identity.id().to_text()))
        .unwrap();
    assert!(sakura.node.request(&wrong, "Sakura".into()).await.is_err());
}

#[tokio::test]
async fn a_friend_asks_for_a_picture_and_gets_it() {
    let (sakura, haru) = (person().await, person().await);
    befriend(&sakura, &haru).await;
    let picture: Vec<u8> = (0..MAX_PICTURE).map(|i| (i % 251) as u8).collect();
    let hash = picture_hash(&picture);

    let profile = Message::Profile { name: "Sakura".into(), picture: Some(hash.clone()), fields: Default::default() };
    sakura.node.send(haru.identity.id(), &profile).await.unwrap();
    assert_eq!(next(&haru.node).await.1, profile);
    haru.node.send(sakura.identity.id(), &Message::PictureAsk { hash: hash.clone() }).await.unwrap();
    assert_eq!(next(&sakura.node).await.1, Message::PictureAsk { hash: hash.clone() });
    sakura.node.send(haru.identity.id(), &Message::Picture { hash: hash.clone(), bytes: picture.clone() }).await.unwrap();
    let (_, Message::Picture { hash: got, bytes }) = next(&haru.node).await else { panic!("a picture") };
    assert_eq!((picture_hash(&bytes), got), (hash.clone(), hash));
}

#[tokio::test]
async fn a_device_without_a_person_is_refused() {
    let haru = person().await;
    let stranger = Node::start(&Device::generate(), Saved::new(None, Circle::default()), &local()).await.unwrap();
    introduce(&[&stranger, &haru.node]);
    assert!(stranger.request(&haru.node.invite().unwrap(), "?".into()).await.is_err());
}

#[tokio::test]
async fn a_friend_closes_the_session_of_a_device_that_was_removed() {
    let (sakura, haru) = (person().await, person().await);
    let laptop = Device::generate();
    let both = sakura.node.own_list().unwrap().changed(&sakura.identity, |d| d.push(entry(&laptop, "Laptop")));
    sakura.node.set_list(both.clone()).await.unwrap();
    befriend(&sakura, &haru).await;
    let on_laptop = Node::start(&laptop, Saved::new(Some(both.clone()), sakura.node.circle()), &local()).await.unwrap();
    introduce(&[&on_laptop, &haru.node, &sakura.node]);
    on_laptop.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.unwrap();
    assert_eq!(next(&haru.node).await.1, Message::Presence(Presence::Online));

    let phone_only = both.changed(&sakura.identity, |d| d.retain(|e| e.device.endpoint != laptop.endpoint()));
    sakura.node.set_list(phone_only.clone()).await.unwrap();
    sakura.node.send(haru.identity.id(), &Message::Presence(Presence::Offline)).await.unwrap();
    assert_eq!(next(&haru.node).await.1, Message::Presence(Presence::Offline));
    assert_eq!(haru.node.circle().friend(&sakura.identity.id()).map(|f| f.list.clone()), Some(phone_only));
    timeout(Duration::from_secs(10), async {
        while on_laptop.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.is_ok() {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("haru no longer talks to the removed laptop");
}

#[tokio::test]
async fn a_removed_device_stays_refused_after_a_restart() {
    let (sakura, haru) = (person().await, person().await);
    let laptop = Device::generate();
    let both = sakura.node.own_list().unwrap().changed(&sakura.identity, |d| d.push(entry(&laptop, "Laptop")));
    sakura.node.set_list(both.clone()).await.unwrap();
    befriend(&sakura, &haru).await;
    assert_eq!(haru.node.circle().friend(&sakura.identity.id()).map(|f| f.list.clone()), Some(both.clone()));

    let phone_only: DeviceList = both.changed(&sakura.identity, |d| d.retain(|e| e.device.endpoint != laptop.endpoint()));
    sakura.node.set_list(phone_only.clone()).await.unwrap();
    sakura.node.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.unwrap();
    next(&haru.node).await;
    let saved = haru.node.circle().to_bytes();
    assert_eq!(Circle::from_bytes(&saved).unwrap().friend(&sakura.identity.id()).map(|f| f.list.clone()), Some(phone_only));
    haru.node.close().await;

    let haru_list = haru.identity.list(vec![entry(&haru.device, "Phone")]);
    let haru_again = Node::start(&haru.device, Saved::new(Some(haru_list), Circle::from_bytes(&saved).unwrap()), &local()).await.unwrap();
    let thief = Node::start(&laptop, Saved::new(Some(both), Circle::default()), &local()).await.unwrap();
    introduce(&[&thief, &haru_again]);
    assert!(thief.request(&haru_again.invite().unwrap(), "Sakura".into()).await.is_err(), "the removed laptop");
}

#[tokio::test]
async fn friends_follow_a_rollover() {
    let (sakura, haru) = (person().await, person().await);
    befriend(&sakura, &haru).await;
    let next_identity = Identity::generate();
    let devices = sakura.node.own_list().unwrap().devices().to_vec();
    let list = sakura.node.roll_over(&sakura.identity, &next_identity, devices).await.unwrap();
    assert_eq!(list.person(), next_identity.id());
    assert_eq!(next(&haru.node).await.1, Message::Moved { from: sakura.identity.id().to_text(), to: next_identity.id().to_text() });
    let circle = haru.node.circle();
    assert!(circle.friend(&sakura.identity.id()).is_none());
    assert_eq!(circle.friend(&next_identity.id()).map(|f| f.name.clone()), Some("Sakura".into()));
    haru.node.send(next_identity.id(), &Message::Presence(Presence::Online)).await.unwrap();
    assert_eq!(next(&sakura.node).await, (Some(haru.identity.id()), Message::Presence(Presence::Online)));
}

async fn restart(who: &Person, circle: Circle) -> Arc<Node> {
    let list = who.node.own_list();
    who.node.close().await;
    Node::start(&who.device, Saved::new(list, circle), &local()).await.unwrap()
}

#[tokio::test]
async fn a_friend_who_missed_lists_fetches_the_ones_between() {
    let (sakura, haru) = (person().await, person().await);
    befriend(&sakura, &haru).await;
    let saved = haru.node.circle();
    haru.node.close().await;

    let laptop = Device::generate();
    let first = sakura.node.own_list().unwrap();
    let second = first.changed(&sakura.identity, |d| d.push(entry(&laptop, "Laptop")));
    sakura.node.set_list(second.clone()).await.unwrap();
    let mut third = second.clone();
    for round in 0..12 {
        third = third.changed(&sakura.identity, |d| d.iter_mut().for_each(|e| e.label = format!("Old {round}")));
        sakura.node.set_list(third.clone()).await.unwrap();
    }

    let haru_again = Node::start(&haru.device, Saved::new(haru.node.own_list(), saved), &local()).await.unwrap();
    introduce(&[&sakura.node, &haru_again]);
    sakura.node.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.unwrap();
    timeout(Duration::from_secs(10), async {
        while haru_again.circle().friend(&sakura.identity.id()).map(|f| f.list.version()) != Some(third.version()) {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the lists between were fetched, in more than one message, and the chain checked");
}

#[tokio::test]
async fn a_friend_offline_during_a_rollover_follows_it_later() {
    let (sakura, haru) = (person().await, person().await);
    befriend(&sakura, &haru).await;
    let saved = haru.node.circle();
    let haru_again = restart(&haru, saved).await;
    haru_again.close().await;

    let next_identity = Identity::generate();
    let devices = sakura.node.own_list().unwrap().devices().to_vec();
    sakura.node.roll_over(&sakura.identity, &next_identity, devices).await.unwrap();

    let haru_back = Node::start(&haru.device, Saved::new(haru.node.own_list(), haru_again.circle()), &local()).await.unwrap();
    introduce(&[&sakura.node, &haru_back]);
    sakura.node.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.ok();
    let moved = timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Moved { to, .. })) = haru_back.next_message().await {
                return to;
            }
        }
    })
    .await
    .expect("the rollover arrived when they met again");
    assert_eq!(moved, next_identity.id().to_text());
}

#[tokio::test]
async fn a_friend_offline_during_two_rollovers_follows_both() {
    let (sakura, haru) = (person().await, person().await);
    befriend(&sakura, &haru).await;
    let saved = haru.node.circle();
    let haru_again = restart(&haru, saved).await;
    haru_again.close().await;

    let (middle, last) = (Identity::generate(), Identity::generate());
    let devices = sakura.node.own_list().unwrap().devices().to_vec();
    sakura.node.roll_over(&sakura.identity, &middle, devices.clone()).await.unwrap();
    sakura.node.roll_over(&middle, &last, devices).await.unwrap();

    let haru_back = Node::start(&haru.device, Saved::new(haru.node.own_list(), haru_again.circle()), &local()).await.unwrap();
    introduce(&[&sakura.node, &haru_back]);
    sakura.node.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.ok();
    timeout(Duration::from_secs(10), async {
        while haru_back.circle().friend(&last.id()).is_none() {
            haru_back.next_message().await;
        }
    })
    .await
    .expect("both rollovers arrived in order");
}

#[tokio::test]
async fn a_request_needs_a_live_ticket_and_friendship_is_saved_through_changes() {
    let (sakura, haru) = (person().await, person().await);
    introduce(&[&sakura.node, &haru.node]);
    let real = haru.node.invite().unwrap().link("t");
    let ticket = real.rsplit('/').next().unwrap();
    let forged = Invite::read(&real.replace(ticket, &"a".repeat(ticket.len()))).unwrap();
    assert!(sakura.node.request(&forged, "Sakura".into()).await.is_err(), "refused in the handshake, before haru's list is shown");
    assert!(timeout(Duration::from_millis(500), haru.node.next_message()).await.is_err(), "no request without the ticket");

    let changed = tokio::spawn({
        let haru = haru.node.clone();
        async move { haru.next_saved().await.circle }
    });
    befriend(&sakura, &haru).await;
    let saved = timeout(Duration::from_secs(5), changed).await.unwrap().unwrap();
    assert!(saved.friend(&sakura.identity.id()).is_some() || haru.node.circle().friend(&sakura.identity.id()).is_some());
}

#[tokio::test]
async fn letters_from_two_of_my_devices_both_arrive() {
    let (sakura, haru) = (person().await, person().await);
    let laptop = Device::generate();
    let both = sakura.node.own_list().unwrap().changed(&sakura.identity, |d| d.push(entry(&laptop, "Laptop")));
    sakura.node.set_list(both.clone()).await.unwrap();
    befriend(&sakura, &haru).await;
    let on_laptop = Node::start(&laptop, Saved::new(Some(both), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_laptop, &haru.node, &sakura.node]);
    on_laptop.catch_up().await;
    timeout(Duration::from_secs(10), async {
        while on_laptop.circle().friend(&haru.identity.id()).is_none() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the laptop learned of haru from the phone");
    on_laptop.catch_up().await;

    sakura.node.post(haru.identity.id(), b"from the phone").await.unwrap();
    on_laptop.post(haru.identity.id(), b"from the laptop").await.unwrap();
    let mut bodies = Vec::new();
    while bodies.len() < 2 {
        if let (_, Message::Letter { body, .. }) = next(&haru.node).await {
            bodies.push(body);
        }
    }
    bodies.sort();
    assert_eq!(bodies, vec![b"from the laptop".to_vec(), b"from the phone".to_vec()]);
}

#[tokio::test]
async fn a_letter_to_a_friend_who_is_here_arrives_once() {
    let (sakura, haru) = (person().await, person().await);
    befriend(&sakura, &haru).await;
    for body in [b"first".as_slice(), b"second".as_slice()] {
        sakura.node.post(haru.identity.id(), body).await.unwrap();
        let (from, message) = next(&haru.node).await;
        assert_eq!(from, Some(sakura.identity.id()));
        assert!(matches!(message, Message::Letter { body: got, .. } if got == body), "each letter once, in order");
    }
    assert!(timeout(Duration::from_millis(500), haru.node.next_message()).await.is_err(), "nothing repeated");
}

#[tokio::test]
async fn every_change_to_the_saved_state_is_reported() {
    let sakura = person().await;
    sakura.node.invite().unwrap();
    timeout(Duration::from_secs(2), sakura.node.next_saved()).await.expect("the first change");
    sakura.node.invite().unwrap();
    timeout(Duration::from_secs(2), sakura.node.next_saved()).await.expect("a change made while the last was saved");
    assert!(timeout(Duration::from_millis(300), sakura.node.next_saved()).await.is_err(), "nothing else changed");

    let first = sakura.node.own_list().unwrap();
    let second = first.changed(&sakura.identity, |d| d[0].label = "Old phone".into());
    sakura.node.set_list(second.clone()).await.unwrap();
    let saved = timeout(Duration::from_secs(2), sakura.node.next_saved()).await.expect("a new list is a change too");
    assert_eq!((saved.list.as_ref(), saved.history.as_slice()), (Some(&second), [first.clone(), second.clone()].as_slice()));
    assert!(Saved::from_bytes(&saved.to_bytes()).unwrap().to_bytes() == saved.to_bytes());
    assert!(sakura.node.set_list(first.changed(&sakura.identity, |_| {})).await.is_err(), "a list off the newest is refused");
    let long = second.changed(&sakura.identity, |d| d[0].label = "x".repeat(65));
    assert!(sakura.node.set_list(long).await.is_err(), "a list that would not verify is refused before it is kept");
    assert!(Saved::from_bytes(&sakura.node.saved().to_bytes()).is_ok(), "and what is saved still opens");
    sakura.node.confirm(&[vec![7; 16]]).await;
    assert!(timeout(Duration::from_millis(300), sakura.node.next_saved()).await.is_err(), "confirming nothing pending changes nothing");
}
