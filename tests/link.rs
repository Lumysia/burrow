use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, Presence, Relays, Saved, Settings};
use n0_mainline::Testnet;
use tokio::time::timeout;

fn settings(bootstrap: Option<&[String]>) -> Settings {
    Settings {
        relays: Relays::None,
        dht: bootstrap.is_some(),
        bootstrap: bootstrap.unwrap_or_default().to_vec(),
        data: None,
        storage: None,
    }
}

async fn befriend(a: &(Identity, Device, Arc<Node>), b: &(Identity, Device, Arc<Node>)) {
    a.2.learn(b.2.addr());
    b.2.learn(a.2.addr());
    a.2.request(&b.2.invite().unwrap(), "A".into()).await.unwrap();
    b.2.next_message().await.unwrap();
    b.2.accept(a.0.id(), "B".into()).await.unwrap();
    a.2.next_message().await.unwrap();
}

async fn person(bootstrap: Option<&[String]>) -> (Identity, Device, Arc<Node>) {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::new()), &settings(bootstrap)).await.unwrap();
    (identity, device, node)
}

async fn link(
    keeper: &Arc<Node>,
    identity: &Identity,
    laptop: &Device,
    fresh: &Arc<Node>,
    target: impl Fn(&burrow::Offer) -> String,
    hand_over: bool,
) -> burrow::Joined {
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = target(&offer);
    let (linking, meeting) =
        tokio::join!(async { timeout(Duration::from_secs(30), keeper.link_device(&target)).await.unwrap().unwrap() }, async {
            timeout(Duration::from_secs(30), joining.meet()).await.unwrap().unwrap()
        });
    assert_eq!(linking.words, meeting.words, "both screens show the same words");
    assert_eq!(linking.words.len(), 4);
    let me = laptop.public();
    let (list, joined) = tokio::join!(linking.confirm(keeper, identity, "Laptop".into(), hand_over), async {
        let mut joined = meeting.joined(&me).await;
        if let Ok(joined) = joined.as_mut()
            && joined.root.is_some()
        {
            meeting.stored(joined).await.expect("the keeper moved");
            fresh.adopt(joined).await.unwrap();
            meeting.live().await;
        }
        joined
    });
    let (list, joined) = (list.unwrap(), joined.unwrap());
    assert_eq!(joined.list, list);
    joined
}

#[tokio::test]
async fn a_new_device_joins_its_person_from_a_qr_code() {
    let (sakura, _, keeper) = person(None).await;
    let (haru, _, haru_node) = person(None).await;
    for (a, b) in [(&keeper, &haru_node), (&haru_node, &keeper)] {
        a.learn(b.addr());
    }
    keeper.request(&haru_node.invite().unwrap(), "Sakura".into()).await.unwrap();
    haru_node.next_message().await.unwrap();
    haru_node.accept(sakura.id(), "Haru".into()).await.unwrap();
    keeper.next_message().await.unwrap();

    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    keeper.learn(fresh.addr());
    let joined = link(&keeper, &sakura, &laptop, &fresh, |offer| offer.link("burrow-test"), false).await;
    assert!(joined.root.is_none(), "the root stays on the keeper");
    assert!(joined.circle.friend(&haru.id()).is_none(), "the grant carries no friends");

    fresh.adopt(&joined).await.unwrap();
    fresh.catch_up().await;
    timeout(Duration::from_secs(10), async {
        while fresh.circle().friend(&haru.id()).is_none() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the friends come along from the keeper");
    fresh.learn(haru_node.addr());
    fresh.send(haru.id(), &Message::Presence(Presence::Online)).await.unwrap();
    let (peer, message) = timeout(Duration::from_secs(10), haru_node.next_message()).await.unwrap().unwrap();
    assert_eq!((peer.person(), peer.device.endpoint, message), (Some(sakura.id()), laptop.endpoint(), Message::Presence(Presence::Online)));
}

#[tokio::test]
async fn the_wrong_code_links_nothing() {
    let (_, _, keeper) = person(None).await;
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let link = offer.link("burrow-test");
    let code = link.split('/').nth(3).unwrap().to_string();
    let wrong = link.replace(&code, "aaaaaaaaaa");
    let waiting = tokio::spawn(async move { timeout(Duration::from_secs(5), joining.meet()).await });
    assert!(keeper.link_device(&wrong).await.is_err());
    assert!(waiting.await.unwrap().is_err(), "the new device is still waiting for its keeper");
}

#[tokio::test]
async fn a_short_code_finds_the_new_device_and_the_keeper_role_can_move() {
    let testnet = Testnet::new(5).await.unwrap();
    let (sakura, _, keeper) = person(Some(&testnet.bootstrap)).await;
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(Some(&testnet.bootstrap))).await.unwrap();
    let joined = link(&keeper, &sakura, &laptop, &fresh, |offer| offer.display_code().to_lowercase(), true).await;
    let root = joined.root.expect("the new keeper holds a root");
    assert_eq!(root.id(), joined.list.person(), "a fresh identity");
    assert_ne!(root.id(), sakura.id(), "the old root no longer counts");
    assert_ne!(root.recovery_phrase(), sakura.recovery_phrase());
    assert_eq!(keeper.own_list().map(|l| l.person()), Some(root.id()), "the old keeper is a plain device of the new identity");
}

#[tokio::test]
async fn one_keeper_meets_and_nothing_is_granted_until_the_device_confirms() {
    let (sakura, _, keeper) = person(None).await;
    let (_, _, other) = person(None).await;
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = offer.link("burrow-test");
    let (linking, meeting) = tokio::join!(keeper.link_device(&target), joining.meet());
    let (linking, meeting) = (linking.unwrap(), meeting.unwrap());
    assert!(timeout(Duration::from_secs(20), other.link_device(&target)).await.unwrap().is_err(), "a second keeper is not met");

    let before = keeper.own_list();
    drop(meeting);
    let refused = timeout(Duration::from_secs(20), linking.confirm(&keeper, &sakura, "Laptop".into(), false)).await.unwrap();
    assert!(refused.is_err(), "the words were never confirmed");
    assert_eq!(keeper.own_list(), before, "the list did not change");
}

#[tokio::test]
async fn a_handover_that_is_never_stored_keeps_the_old_identity() {
    let (sakura, _, keeper) = person(None).await;
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = offer.link("burrow-test");
    let (linking, meeting) = tokio::join!(keeper.link_device(&target), joining.meet());
    let (linking, meeting) = (linking.unwrap(), meeting.unwrap());
    let me = laptop.public();
    let before = keeper.circle().to_bytes();
    let (handed, joined) = tokio::join!(linking.confirm(&keeper, &sakura, "Laptop".into(), true), async {
        let joined = meeting.joined(&me).await;
        drop(meeting);
        joined
    });
    assert!(joined.unwrap().root.is_some(), "the new device got a root but never said it kept it");
    assert!(handed.is_err(), "no handover without the new device's word");
    let list = keeper.own_list().unwrap();
    assert_eq!(list.person(), sakura.id(), "the keeper still speaks for the old person");
    let renamed = list.changed(&sakura, |devices| devices[0].label = "Old phone".into());
    renamed.verify().unwrap();
    assert_eq!(keeper.circle().to_bytes(), before, "no rollover is waiting to go out");
}

#[tokio::test]
async fn a_new_device_goes_live_only_once_the_keeper_has_moved() {
    let sakura = person(None).await;
    let haru = person(None).await;
    befriend(&sakura, &haru).await;
    let (identity, keeper) = (&sakura.0, &sakura.2);
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = offer.link("burrow-test");
    let (linking, meeting) = tokio::join!(keeper.link_device(&target), joining.meet());
    let (linking, meeting) = (linking.unwrap(), meeting.unwrap());
    let me = laptop.public();
    let confirming = linking.confirm(keeper, identity, "Laptop".into(), true);
    let (handed, joined) = tokio::join!(confirming, async {
        let mut joined = meeting.joined(&me).await.unwrap();
        keeper.close().await;
        let stored = meeting.stored(&mut joined).await;
        (joined, stored)
    });
    let (joined, stored) = joined;
    assert!(joined.root.is_some());
    assert!(stored.is_err(), "the keeper never said it moved");
    assert!(handed.is_err());
    assert!(fresh.own_list().is_none(), "the new device stayed offline");
    assert!(haru.2.circle().friend(&identity.id()).is_some(), "no friend moved");
    let moved = timeout(Duration::from_millis(500), haru.2.next_message()).await;
    assert!(!matches!(moved, Ok(Some((_, Message::Moved { .. })))));

    let restarted = Node::start(&laptop, Saved::new(Some(joined.list.clone()), joined.circle.clone()), &settings(None)).await.unwrap();
    restarted.learn(haru.2.addr());
    haru.2.learn(restarted.addr());
    let _ = restarted.send(haru.0.id(), &Message::Presence(Presence::Online)).await;
    let moved = timeout(Duration::from_secs(1), haru.2.next_message()).await;
    assert!(!matches!(moved, Ok(Some((_, Message::Moved { .. })))), "a restart from the saved grant moves nobody");
    assert!(haru.2.circle().friend(&identity.id()).is_some());
    assert!(haru.2.circle().friend(&joined.list.person()).is_none());
}

#[tokio::test]
async fn a_handover_fails_when_the_list_changed_while_it_waited() {
    let (sakura, phone, keeper) = person(None).await;
    let stolen = Device::generate();
    let first = keeper.own_list().unwrap();
    let with_stolen = first.changed(&sakura, |d| d.push(DeviceEntry { device: stolen.public(), label: "Tablet".into(), added: 0 }));
    keeper.set_list(with_stolen.clone()).await.unwrap();
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = offer.link("burrow-test");
    let (linking, meeting) = tokio::join!(keeper.link_device(&target), joining.meet());
    let (linking, meeting) = (linking.unwrap(), meeting.unwrap());
    let me = laptop.public();
    let without_stolen = with_stolen.changed(&sakura, |d| d.retain(|e| e.device.endpoint == phone.endpoint()));
    let (handed, stored) = tokio::join!(linking.confirm(&keeper, &sakura, "Laptop".into(), true), async {
        let mut joined = meeting.joined(&me).await.unwrap();
        assert!(joined.list.find(&stolen.endpoint()).is_some(), "built from the list before the removal");
        keeper.set_list(without_stolen.clone()).await.unwrap();
        meeting.stored(&mut joined).await
    });
    assert!(handed.is_err(), "the keeper does not move to a list that brings the stolen tablet back");
    assert!(stored.is_err());
    assert_eq!(keeper.own_list(), Some(without_stolen));
}

#[tokio::test]
async fn after_a_handover_both_keepers_and_the_friend_hold_the_same_pair() {
    let sakura = person(None).await;
    let haru = person(None).await;
    befriend(&sakura, &haru).await;
    let (identity, keeper) = (&sakura.0, &sakura.2);
    let first = keeper.own_list().unwrap();
    let spare = DeviceEntry { device: Device::generate().public(), label: "Old tablet".into(), added: 0 };
    let second = first.changed(identity, |d| d.push(spare));
    keeper.set_list(second.clone()).await.unwrap();
    keeper.set_list(second.changed(identity, |d| d.truncate(1))).await.unwrap();
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    keeper.learn(fresh.addr());
    let joined = link(keeper, identity, &laptop, &fresh, |offer| offer.link("burrow-test"), true).await;
    let new_id = joined.list.person();
    for node in [keeper, &fresh] {
        node.learn(haru.2.addr());
        haru.2.learn(node.addr());
    }
    let agreed = || {
        let theirs = haru.2.pair_with(&new_id);
        theirs.is_some() && theirs == keeper.pair_with(&haru.0.id()) && theirs == fresh.pair_with(&haru.0.id())
    };
    timeout(Duration::from_secs(20), async {
        while !agreed() {
            keeper.catch_up().await;
            fresh.catch_up().await;
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("one pair across the old keeper, the new keeper and the friend");
}

#[tokio::test]
async fn a_handover_with_many_friends_fits_and_the_new_keeper_gets_them_all() {
    let sakura = person(None).await;
    let (identity, keeper) = (&sakura.0, &sakura.2);
    let mut friends = Vec::new();
    for _ in 0..58 {
        let friend = person(None).await;
        befriend(&sakura, &friend).await;
        friends.push(friend);
    }
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    keeper.learn(fresh.addr());
    fresh.learn(keeper.addr());
    let joined = link(keeper, identity, &laptop, &fresh, |offer| offer.link("burrow-test"), true).await;
    let new_id = joined.list.person();
    timeout(Duration::from_secs(30), async {
        while friends.iter().any(|f| fresh.circle().friend(&f.0.id()).is_none()) {
            fresh.catch_up().await;
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("all 58 friendships reach the new keeper");
    assert_eq!(fresh.own_list().map(|l| l.person()), Some(new_id));
}

#[tokio::test]
async fn a_half_sent_to_the_old_keeper_after_the_handover_reaches_the_new_one() {
    let sakura = person(None).await;
    let haru = person(None).await;
    befriend(&sakura, &haru).await;
    let (identity, keeper) = (&sakura.0, &sakura.2);
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    keeper.learn(fresh.addr());
    fresh.learn(keeper.addr());
    let joined = link(keeper, identity, &laptop, &fresh, |offer| offer.link("burrow-test"), true).await;
    let new_id = joined.list.person();
    timeout(Duration::from_secs(10), async {
        while fresh.circle().friend(&haru.0.id()).is_none() {
            fresh.catch_up().await;
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the new keeper took the friendship");

    keeper.learn(haru.2.addr());
    haru.2.learn(keeper.addr());
    timeout(Duration::from_secs(10), async {
        while keeper.pair_with(&haru.0.id()).is_none() || haru.2.pair_with(&new_id) != keeper.pair_with(&haru.0.id()) {
            keeper.catch_up().await;
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("haru followed through the old keeper and both hold the new pair");
    keeper.close().await;

    fresh.learn(haru.2.addr());
    haru.2.learn(fresh.addr());
    timeout(Duration::from_secs(10), async {
        while fresh.pair_with(&haru.0.id()).is_none() || fresh.pair_with(&haru.0.id()) != haru.2.pair_with(&new_id) {
            fresh.catch_up().await;
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the new keeper gets the half from haru itself, with the old keeper gone");
}
