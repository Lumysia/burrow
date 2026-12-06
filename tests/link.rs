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
        let joined = meeting.joined(&me).await.unwrap();
        fresh.adopt(&joined).await.unwrap();
        fresh.catch_up().await;
        timeout(Duration::from_secs(30), fresh.joined()).await.expect("the first sync finished");
        meeting.live().await.unwrap();
        joined
    });
    let list = list.unwrap();
    assert_eq!(joined.list, list);
    joined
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
    let joined = link(keeper, identity, &laptop, &fresh, |offer| offer.link("burrow-test"), false).await;
    assert!(joined.root.is_none(), "the root stays on the keeper");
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
    let joined = link(&keeper, &sakura, &laptop, &fresh, |offer| offer.display_code().to_lowercase(), true).await;
    let root = joined.root.expect("the new keeper holds the root");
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
async fn a_joining_device_restarted_cold_finishes_from_the_keeper_it_finds_by_the_granted_finding() {
    let testnet = Testnet::new(5).await.unwrap();
    let sakura = person(Some(&testnet.bootstrap)).await;
    let haru = person(Some(&testnet.bootstrap)).await;
    befriend(&sakura, &haru).await;
    let (identity, keeper) = (&sakura.0, &sakura.2);
    let laptop = Device::generate();
    let dht = settings(Some(&testnet.bootstrap));
    let fresh = Node::start(&laptop, Saved::new(None, Circle::new()), &dht).await.unwrap();
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = offer.link("burrow-test");
    let (linking, meeting) = tokio::join!(keeper.link_device(&target), joining.meet());
    let (linking, meeting) = (linking.unwrap(), meeting.unwrap());
    let me = laptop.public();
    let (handed, saved) = tokio::join!(linking.confirm(keeper, identity, "Laptop".into(), true), async {
        let joined = meeting.joined(&me).await.unwrap();
        fresh.adopt(&joined).await.unwrap();
        let saved = fresh.saved();
        fresh.close().await;
        drop(meeting);
        saved
    });
    assert!(handed.is_err(), "no Live, so the old keeper does not report success");
    assert!(saved.circle.friend(&haru.0.id()).is_none());

    let back = Node::start(&laptop, saved, &dht).await.unwrap();
    back.catch_up().await;
    timeout(Duration::from_secs(30), back.joined()).await.expect("found the keeper by the granted finding and synced");
    assert!(back.circle().friend(&haru.0.id()).is_some());
}

#[tokio::test]
async fn a_joining_device_lets_nothing_of_its_own_escape() {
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
    let finding = keeper.finding_secret();
    let (_, _) = tokio::join!(linking.confirm(keeper, identity, "Laptop".into(), false), async {
        let joined = meeting.joined(&me).await.unwrap();
        fresh.adopt(&joined).await.unwrap();
    });
    keeper.learn(fresh.addr());
    fresh.learn(keeper.addr());
    fresh.catch_up().await;
    timeout(Duration::from_secs(10), fresh.joined()).await.unwrap();
    assert_eq!(keeper.finding_secret(), finding, "the keeper never took anything from the joining device");
    assert_eq!(fresh.finding_secret(), finding, "and the new device uses the person's from the grant on");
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
