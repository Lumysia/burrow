use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, Presence, Relays, Saved, Settings};
use n0_mainline::Testnet;
use tokio::time::timeout;

fn settings(bootstrap: Option<&[String]>) -> Settings {
    Settings {
        relays: Relays::None,
        proxy: Default::default(),
        direct_too: false,
        dht: bootstrap.is_some(),
        bootstrap: bootstrap.unwrap_or_default().to_vec(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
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
) -> (burrow::Joined, Option<Identity>) {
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
        let joined = meeting.joined(&me).await.unwrap();
        fresh.adopt(&joined).await.unwrap();
        meeting.live().await.unwrap();
        assert_eq!(joined.keeper, hand_over);
        let root = if joined.keeper {
            let handover = meeting.handover(&joined, &me).await.unwrap();
            meeting.taken(fresh, &handover).await.unwrap();
            Some(handover.identity)
        } else {
            None
        };
        (joined, root)
    });
    let list = list.unwrap();
    assert_eq!(fresh.own_list().as_ref(), Some(&list), "both sides hold the same newest list");
    (joined.0, joined.1)
}

#[tokio::test]
async fn a_new_device_joins_its_person_from_a_qr_code_and_takes_its_friends() {
    let sakura = person(None).await;
    let haru = person(None).await;
    befriend(&sakura, &haru).await;
    let (identity, keeper) = (&sakura.0, &sakura.2);
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    keeper.learn(fresh.addr());
    fresh.learn(keeper.addr());
    let (_, root) = link(keeper, identity, &laptop, &fresh, |offer| offer.link("burrow-test"), false).await;
    assert!(root.is_none(), "the root stays on the keeper");
    assert!(fresh.circle().friend(&haru.0.id()).is_some(), "the friends came from the keeper");
    assert_eq!(fresh.finding_secret(), keeper.finding_secret());

    fresh.learn(haru.2.addr());
    fresh.send(haru.0.id(), &Message::Presence(Presence::Online)).await.unwrap();
    let (peer, message) = timeout(Duration::from_secs(10), haru.2.next_message()).await.unwrap().unwrap();
    assert_eq!(
        (peer.person(), peer.device.endpoint, message),
        (Some(identity.id()), laptop.endpoint(), Message::Presence(Presence::Online))
    );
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
async fn the_keeper_role_moves_with_the_root_and_the_person_stays_the_same() {
    let testnet = Testnet::new(5).await.unwrap();
    let (sakura, _, keeper) = person(Some(&testnet.bootstrap)).await;
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(Some(&testnet.bootstrap))).await.unwrap();
    let (_, root) = link(&keeper, &sakura, &laptop, &fresh, |offer| offer.display_code().to_lowercase(), true).await;
    let root = root.expect("the new keeper holds the root");
    assert!(fresh.is_keeper() && !keeper.is_keeper(), "the list names the new keeper only");
    let fork = keeper.own_list().unwrap().changed(&sakura, |d| d[0].label = "fork".into());
    assert!(keeper.set_list(fork).await.is_err(), "the old device no longer signs, though it still has the root");
    assert_eq!(root.id(), sakura.id(), "the same person");
    assert_eq!(root.recovery_phrase(), sakura.recovery_phrase(), "and the same recovery phrase");
    assert_eq!(fresh.own_list().map(|l| l.person()), Some(sakura.id()));
    let next = fresh.own_list().unwrap().changed(&root, |d| d.retain(|e| e.device.endpoint == laptop.endpoint()));
    fresh.set_list(next).await.expect("the new keeper can change the list");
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
async fn a_handover_succeeds_only_once_the_new_keeper_holds_every_friend() {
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
    link(keeper, identity, &laptop, &fresh, |offer| offer.link("burrow-test"), true).await;
    let saved = fresh.saved();
    keeper.close().await;
    assert_eq!(friends.iter().filter(|f| saved.circle.friend(&f.0.id()).is_some()).count(), 58, "every friend, before success");
    for friend in &friends {
        assert_eq!(fresh.pair_with(&friend.0.id()), friend.2.pair_with(&identity.id()), "with the same keys");
    }
}

#[tokio::test]
async fn the_new_device_has_everything_from_the_keeper_alone_including_removals() {
    let sakura = person(None).await;
    let (identity, keeper) = (&sakura.0, &sakura.2);
    let mut friends = Vec::new();
    for _ in 0..3 {
        let friend = person(None).await;
        befriend(&sakura, &friend).await;
        friends.push(friend);
    }
    let mut ended = Vec::new();
    for _ in 0..70 {
        let gone = person(None).await;
        befriend(&sakura, &gone).await;
        keeper.remove(gone.0.id()).await.unwrap();
        ended.push(gone.0.id());
        gone.2.close().await;
    }
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    link(keeper, identity, &laptop, &fresh, |offer| offer.link("burrow-test"), false).await;
    let circle = fresh.saved().circle;
    assert!(friends.iter().all(|f| circle.friend(&f.0.id()).is_some()), "every friend, before any sibling sync");
    assert!(ended.iter().all(|p| circle.friend(p).is_none()));
    assert_eq!(circle.removed_count(), 70, "every tombstone came along, so no old device can bring them back");
}

#[tokio::test]
async fn only_one_device_is_linked_at_a_time() {
    let (_, _, keeper) = person(None).await;
    let (first, second) = (Device::generate(), Device::generate());
    let one = Node::start(&first, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let two = Node::start(&second, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let ((offer_one, joining_one), (offer_two, joining_two)) = (one.offer_link().await.unwrap(), two.offer_link().await.unwrap());
    let target = offer_one.link("t");
    let (linking, _meeting) = tokio::join!(keeper.link_device(&target), joining_one.meet());
    let linking = linking.unwrap();
    assert!(keeper.link_device(&offer_two.link("t")).await.is_err(), "a second handover cannot start while one is open");
    drop(linking);
    let target = offer_two.link("t");
    let (again, met) = tokio::join!(keeper.link_device(&target), joining_two.meet());
    assert!(again.is_ok() && met.is_ok(), "and can once the first is done");
}

#[tokio::test]
async fn a_friend_two_identities_behind_follows_the_whole_chain_from_a_synced_device() {
    let sakura = person(None).await;
    let haru = person(None).await;
    befriend(&sakura, &haru).await;
    let (a, keeper) = (&sakura.0, &sakura.2);
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    keeper.learn(fresh.addr());
    fresh.learn(keeper.addr());
    link(keeper, a, &laptop, &fresh, |offer| offer.link("burrow-test"), false).await;
    for _ in 0..50 {
        if haru.2.circle().friend(&a.id()).is_some_and(|f| f.list.find(&laptop.public().endpoint).is_some()) {
            break;
        }
        keeper.catch_up().await;
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(haru.2.circle().friend(&a.id()).is_some_and(|f| f.list.find(&laptop.public().endpoint).is_some()), "haru knows the laptop");

    let saved = haru.2.saved();
    haru.2.close().await;
    let (b, c) = (Identity::generate(), Identity::generate());
    let entries = keeper.own_list().unwrap().devices().to_vec();
    keeper.roll_over(a, &b, entries.clone()).await.unwrap();
    keeper.roll_over(&b, &c, entries).await.unwrap();
    for _ in 0..30 {
        timeout(Duration::from_secs(5), keeper.catch_up()).await.ok();
        if fresh.own_list().is_some_and(|l| l.person() == c.id()) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(fresh.own_list().is_some_and(|l| l.person() == c.id()), "the laptop followed both rollovers");
    keeper.catch_up().await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    keeper.close().await;

    let back = Node::start(&haru.1, saved, &settings(None)).await.unwrap();
    back.learn(fresh.addr());
    fresh.learn(back.addr());
    for _ in 0..40 {
        fresh.catch_up().await;
        if back.circle().friend(&c.id()).is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(back.circle().friend(&c.id()).is_some(), "haru followed A to B to C through the laptop, with the keeper gone");
}

#[tokio::test]
async fn a_device_that_never_says_it_is_ready_is_taken_off_the_list() {
    let (sakura, _, keeper) = person(None).await;
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = offer.link("burrow-test");
    let (linking, meeting) = tokio::join!(keeper.link_device(&target), joining.meet());
    let (linking, meeting) = (linking.unwrap(), meeting.unwrap());
    let me = laptop.public();
    let (confirmed, joined) = tokio::join!(linking.confirm(&keeper, &sakura, "Laptop".into(), false), async move {
        let joined = meeting.joined(&me).await;
        drop(meeting);
        joined
    });
    assert!(joined.is_ok(), "the snapshot arrived");
    assert!(confirmed.is_err(), "without Live the link failed");
    let list = keeper.own_list().unwrap();
    assert!(list.find(&laptop.public().endpoint).is_none(), "the device was taken off again");
    assert_eq!(list.version(), 3, "the list that named it was installed before the grant, then one without it");
    assert!(keeper.link_device("burrow-test://link/nothing").await.is_err_and(|e| !e.to_string().contains("another device")));
}

#[tokio::test]
async fn a_new_keeper_holds_the_lists_before_it_so_a_friend_far_behind_can_chain() {
    let (sakura, phone, keeper) = person(None).await;
    for label in ["Tablet", "Phone"] {
        let list = keeper.own_list().unwrap().changed(&sakura, |devices| {
            devices.retain(|d| d.device.endpoint == phone.public().endpoint);
            devices[0].label = label.into();
        });
        keeper.set_list(list).await.unwrap();
    }
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let (joined, _) = link(&keeper, &sakura, &laptop, &fresh, |offer| offer.link("burrow-test"), true).await;
    assert_eq!(joined.list.version(), 4);
    let versions: Vec<u64> = fresh.history().iter().map(|l| l.version()).collect();
    assert_eq!(versions, [1, 2, 3, 4, 5], "and the list naming it the keeper");
}

#[tokio::test]
async fn an_interrupted_handover_leaves_one_keeper() {
    let (sakura, _, keeper) = person(None).await;
    let laptop = Device::generate();
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &settings(None)).await.unwrap();
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = offer.link("burrow-test");
    let (linking, meeting) = tokio::join!(keeper.link_device(&target), joining.meet());
    let (linking, meeting) = (linking.unwrap(), meeting.unwrap());
    let me = laptop.public();
    let (confirmed, _) = tokio::join!(linking.confirm(&keeper, &sakura, "Laptop".into(), true), async {
        let joined = meeting.joined(&me).await.unwrap();
        fresh.adopt(&joined).await.unwrap();
        meeting.live().await.unwrap();
        let handover = meeting.handover(&joined, &me).await.unwrap();
        drop(meeting);
        handover.identity
    });
    assert!(confirmed.is_err(), "the old keeper never heard the role was taken");
    assert!(!keeper.is_keeper(), "once the root went out, the list names the new device");
    let fork = keeper.own_list().unwrap().changed(&sakura, |d| d[0].label = "fork".into());
    assert!(keeper.set_list(fork).await.is_err(), "the old device signs no second version");
    assert!(keeper.link_device("burrow-test://link/nothing").await.is_err_and(|e| e.to_string().contains("not the keeper")));
    let named = keeper.own_list().unwrap();
    assert_eq!(named.keeper(), Some(laptop.endpoint()));
    assert!(keeper.own_list().unwrap().find(&laptop.endpoint()).is_some(), "it stays linked, as a plain device");
}
