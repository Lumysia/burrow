use std::{sync::Arc, time::Duration};

use super::*;
use crate::{Device, DeviceEntry, Identity, Relays, Saved};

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

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !done() {
        assert!(tokio::time::Instant::now() < deadline, "timed out waiting: {what}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

async fn befriend(a: &Arc<Node>, b: &Arc<Node>, b_person: PersonId, a_person: PersonId) {
    a.learn(b.addr());
    b.learn(a.addr());
    a.request(&b.invite().unwrap(), "Sakura".into()).await.unwrap();
    b.next_message().await.unwrap();
    b.accept(a_person, "Haru".into()).await.unwrap();
    a.next_message().await.unwrap();
    assert!(a.circle().friend(&b_person).is_some());
}

#[tokio::test]
async fn each_side_knows_whether_a_friends_app_speaks_its_wire_version() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    on_tablet.speak_wire(None);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    use crate::session::Compat;
    until("the new app sees the old one needs an update", || on_phone.compat([tablet.public().endpoint]) == Some(Compat::TheyNeedUpdate))
        .await;
    until("the old one, speaking newer code, sees it is behind", || {
        on_tablet.compat([phone.public().endpoint]) == Some(Compat::Compatible)
    })
    .await;
    assert_eq!(on_phone.compat([Device::generate().public().endpoint]), None, "a device never met is unknown");
}

#[tokio::test]
async fn removing_a_device_gives_every_friend_new_keys() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let both = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let on_phone = Node::start(&phone, Saved::new(Some(both.clone()), Circle::default()), &local()).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let keys = |node: &Node, person: &PersonId| {
        let circle = node.circle();
        circle.friend(person).map(|f| (circle.pair(person), f.finding))
    };
    until("both hold the same keys", || {
        keys(&on_phone, &haru.id()).map(|k| k.0) == keys(&on_tablet, &sakura.id()).map(|k| k.0)
            && keys(&on_tablet, &sakura.id()).and_then(|k| k.1) == Some(*on_phone.circle().finding())
    })
    .await;
    let (pair, finding) = (keys(&on_phone, &haru.id()).unwrap().0, *on_phone.circle().finding());

    on_phone.set_list(both.changed(&sakura, |d| d.truncate(1))).await.unwrap();
    until("haru took the new keys", || {
        let (mine, theirs) = (keys(&on_phone, &haru.id()).unwrap(), keys(&on_tablet, &sakura.id()).unwrap());
        mine.0 == theirs.0 && theirs.1 == Some(*on_phone.circle().finding())
    })
    .await;
    let now = keys(&on_phone, &haru.id()).unwrap().0;
    assert_ne!(now, pair);
    assert!(*on_phone.circle().finding() > finding && on_phone.circle().finding().secret != finding.secret);
}

#[tokio::test]
async fn a_friendship_made_on_one_device_reaches_the_others_and_so_does_its_end() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let on_phone = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &local()).await.unwrap();
    let on_laptop = Node::start(&laptop, Saved::new(Some(list), Circle::default()), &local()).await.unwrap();
    on_phone.learn(on_laptop.addr());
    on_laptop.learn(on_phone.addr());
    on_laptop.catch_up().await;
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;

    let pair = |node: &Node| node.circle().pair(&haru.id());
    until("the laptop knows haru", || pair(&on_laptop).is_some() && pair(&on_laptop) == pair(&on_phone)).await;
    assert_eq!(on_laptop.circle().finding(), on_phone.circle().finding());

    on_phone.remove(haru.id()).await.unwrap();
    until("the laptop let haru go", || on_laptop.circle().friend(&haru.id()).is_none()).await;
    until("and took the new finding secret", || on_laptop.circle().finding() == on_phone.circle().finding()).await;
}

#[tokio::test]
async fn a_friendship_made_while_an_own_device_was_away_reaches_it_when_it_comes_back() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let (kai, watch) = (Identity::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let on_phone = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &local()).await.unwrap();
    let on_laptop = Node::start(&laptop, Saved::new(Some(list), Circle::default()), &local()).await.unwrap();
    on_phone.learn(on_laptop.addr());
    on_laptop.learn(on_phone.addr());
    on_laptop.catch_up().await;
    let on_watch =
        Node::start(&watch, Saved::new(Some(kai.list(vec![entry(&watch, "Watch")])), Circle::default()), &local()).await.unwrap();
    befriend(&on_phone, &on_watch, kai.id(), sakura.id()).await;
    until("the laptop knows kai", || on_laptop.circle().friend(&kai.id()).is_some()).await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    let away = on_laptop.saved();
    on_laptop.close().await;

    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;

    let back = Node::start(&laptop, away, &local()).await.unwrap();
    on_phone.learn(back.addr());
    back.learn(on_phone.addr());
    back.catch_up().await;
    until("the laptop learned haru after coming back", || back.circle().friend(&haru.id()).is_some()).await;
    assert_eq!(back.circle().pair(&haru.id()), on_phone.circle().pair(&haru.id()));
}

#[tokio::test]
async fn a_friendship_reaches_an_own_device_through_a_friend_without_the_two_ever_meeting() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let (kai, watch) = (Identity::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let on_phone = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &local()).await.unwrap();
    let on_laptop = Node::start(&laptop, Saved::new(Some(list), Circle::default()), &local()).await.unwrap();
    on_phone.learn(on_laptop.addr());
    on_laptop.learn(on_phone.addr());
    on_laptop.catch_up().await;
    let on_watch =
        Node::start(&watch, Saved::new(Some(kai.list(vec![entry(&watch, "Watch")])), Circle::default()), &local()).await.unwrap();
    befriend(&on_phone, &on_watch, kai.id(), sakura.id()).await;
    until("the laptop knows kai", || on_laptop.circle().friend(&kai.id()).is_some()).await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    let away = on_laptop.saved();
    on_laptop.close().await;

    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    on_phone.set_setting("app.theme", Some("dusk".into())).unwrap();
    on_phone.set_friend_note(haru.id(), "app.nickname", Some("Bun".into())).unwrap();
    tokio::time::sleep(Duration::from_millis(500)).await;
    let pair = on_phone.circle().pair(&haru.id());
    on_phone.close().await;

    let back = Node::start(&laptop, away, &local()).await.unwrap();
    back.learn(on_watch.addr());
    on_watch.learn(back.addr());
    back.catch_up().await;
    until("the laptop learned haru from what kai held", || back.circle().friend(&haru.id()).is_some()).await;
    assert_eq!(back.circle().pair(&haru.id()), pair);
    assert_eq!(back.setting("app.theme").as_deref(), Some("dusk"));
    assert_eq!(back.friend_notes(&haru.id()).get("app.nickname").map(String::as_str), Some("Bun"));
}

async fn direct_id(node: &Arc<Node>) -> Vec<u8> {
    let found = async {
        loop {
            if let Some((_, Message::Direct { id, .. })) = node.next_message().await {
                return id;
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(20), found).await.expect("a direct message")
}

fn reach(node: &Node, id: &[u8]) -> Option<bool> {
    node.sent_reach().into_iter().find(|(_, held, _)| held == id).map(|(_, _, delivered)| delivered)
}

#[tokio::test]
async fn a_message_for_an_offline_friend_is_held_by_a_common_friend_and_arrives_with_the_sender_gone() {
    let start = |identity: &Identity, device: &Device| {
        let list = identity.list(vec![entry(device, "Device")]);
        let device = device.clone();
        async move { Node::start(&device, Saved::new(Some(list), Circle::default()), &local()).await.unwrap() }
    };
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let (kai, watch) = (Identity::generate(), Device::generate());
    let (on_phone, on_tablet, on_watch) = (start(&sakura, &phone).await, start(&haru, &tablet).await, start(&kai, &watch).await);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    befriend(&on_phone, &on_watch, kai.id(), sakura.id()).await;
    befriend(&on_tablet, &on_watch, kai.id(), haru.id()).await;
    let away = on_tablet.saved();
    on_tablet.close().await;

    let id = on_phone.send_direct(haru.id(), "see you at six", None, Vec::new()).await.unwrap().to_vec();
    let held = async {
        while reach(&on_phone, &id) != Some(false) {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    };
    tokio::time::timeout(Duration::from_secs(30), held).await.expect("kai said it holds the message");
    on_phone.close().await;

    let back = Node::start(&tablet, away, &local()).await.unwrap();
    back.learn(on_watch.addr());
    on_watch.learn(back.addr());
    back.catch_up().await;
    assert_eq!(direct_id(&back).await, id, "kai handed it over with the sender gone");
}

#[tokio::test]
async fn a_delivery_mark_reaches_an_own_device_that_was_away_when_the_friend_took_the_message() {
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let (kai, watch) = (Identity::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let on_phone = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &local()).await.unwrap();
    let on_laptop = Node::start(&laptop, Saved::new(Some(list), Circle::default()), &local()).await.unwrap();
    on_phone.learn(on_laptop.addr());
    on_laptop.learn(on_phone.addr());
    on_laptop.catch_up().await;
    let start = |identity: &Identity, device: &Device| {
        let list = identity.list(vec![entry(device, "Device")]);
        let device = device.clone();
        async move { Node::start(&device, Saved::new(Some(list), Circle::default()), &local()).await.unwrap() }
    };
    let (on_tablet, on_watch) = (start(&haru, &tablet).await, start(&kai, &watch).await);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    befriend(&on_phone, &on_watch, kai.id(), sakura.id()).await;
    until("the laptop knows both", || on_laptop.circle().friend(&kai.id()).is_some() && on_laptop.circle().friend(&haru.id()).is_some())
        .await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    let away = on_laptop.saved();
    on_laptop.close().await;

    on_phone.send_direct(haru.id(), "see you at six", None, Vec::new()).await.unwrap();
    let id = direct_id(&on_tablet).await;
    on_tablet.confirm(std::slice::from_ref(&id)).await;
    until("the phone saw it delivered", || reach(&on_phone, &id) == Some(true)).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    on_phone.close().await;
    on_tablet.close().await;

    let back = Node::start(&laptop, away, &local()).await.unwrap();
    back.learn(on_watch.addr());
    on_watch.learn(back.addr());
    back.catch_up().await;
    until("the laptop learned it was delivered", || reach(&back, &id) == Some(true)).await;
}

#[tokio::test]
async fn a_direct_message_counts_as_delivered_only_once_the_app_confirms_it() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list.clone()), Circle::default()), &local()).await.unwrap();
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let direct = |node: Arc<Node>| async move {
        loop {
            if let Some((_, Message::Direct { id, .. })) = node.next_message().await {
                return id;
            }
        }
    };
    let waiting = |node: &Node| node.circle().items.waiting_for(&tablet.endpoint(), now()).len();

    on_phone.send_direct(haru.id(), "keep this", None, Vec::new()).await.unwrap();
    let id = tokio::time::timeout(Duration::from_secs(10), direct(on_tablet.clone())).await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(waiting(&on_phone), 1, "taken in, not yet kept by the app");

    let saved = on_tablet.saved();
    let key: [u8; 16] = id.as_slice().try_into().unwrap();
    assert!(!saved.circle.items.confirmed(&key), "a snapshot holds it as pending");
    on_tablet.close().await;
    let back = Node::start(&tablet, saved, &local()).await.unwrap();
    on_phone.learn(back.addr());
    back.learn(on_phone.addr());
    back.catch_up().await;
    let again = tokio::time::timeout(Duration::from_secs(10), direct(back.clone())).await.expect("given to the app again");
    assert_eq!(again, id);
    back.confirm(&[id]).await;
    until("the phone heard it was kept", || waiting(&on_phone) == 0).await;
}

#[tokio::test]
async fn a_hold_does_not_let_its_sender_fetch_what_the_holder_got_elsewhere() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let (kai, laptop) = (Identity::generate(), Device::generate());
    let start = |identity: &Identity, device: &Device| {
        let list = identity.list(vec![entry(device, "Device")]);
        let device = device.clone();
        async move { Node::start(&device, Saved::new(Some(list), Circle::default()), &local()).await.unwrap() }
    };
    let (on_phone, on_tablet, on_laptop) = (start(&sakura, &phone).await, start(&haru, &tablet).await, start(&kai, &laptop).await);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    on_laptop.learn(on_tablet.addr());
    on_tablet.learn(on_laptop.addr());
    on_laptop.request(&on_tablet.invite().unwrap(), "Kai".into()).await.unwrap();
    on_tablet.next_message().await.unwrap();
    on_tablet.accept(kai.id(), "Haru".into()).await.unwrap();
    on_laptop.next_message().await.unwrap();

    let note = on_phone.attach(vec![4; 30_000], "for haru".into(), "x".into()).await.unwrap();
    on_phone.send_direct(haru.id(), "here", None, vec![note.clone()]).await.unwrap();
    on_tablet.fetch_attachment(sakura.id(), &note).await.unwrap();

    let draft = crate::Draft { from: kai.id(), to: sakura.id(), sent: now(), kind: 1, content: b"anything" };
    let item = crate::Item::seal(&laptop, draft, &[phone.public()]).unwrap();
    let blob = (*note.hash().unwrap().as_bytes(), crate::attachments::sealed_size(note.size).unwrap());
    let session = on_laptop.link(tablet.endpoint().into(), Some(haru.id())).await.unwrap();
    write(&session, &Wire::Hold { tag: [1; 32], item: Box::new(item), blobs: vec![blob] }).await.unwrap();
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(on_laptop.fetch_attachment(haru.id(), &note).await.is_err(), "naming a hash in a Hold grants nothing");
}

#[tokio::test]
async fn a_removed_device_cannot_read_letters_left_under_the_pair_that_followed() {
    let testnet = n0_mainline::Testnet::new(5).await.unwrap();
    let dht = Settings {
        relays: Relays::None,
        proxy: Default::default(),
        direct_too: false,
        dht: true,
        bootstrap: testnet.bootstrap.clone(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    };
    let (sakura, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let both = sakura.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let on_phone = Node::start(&phone, Saved::new(Some(both.clone()), Circle::default()), &dht).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &dht).await.unwrap();
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let stolen = on_phone.circle().pair(&haru.id()).unwrap();

    on_phone.set_list(both.changed(&sakura, |d| d.truncate(1))).await.unwrap();
    let agreed = || on_phone.circle().pair(&haru.id()) == on_tablet.circle().pair(&sakura.id());
    until("haru took the new half", || agreed() && on_tablet.circle().pair(&sakura.id()).unwrap() != stolen).await;
    on_phone.close().await;
    on_tablet.post(sakura.id(), b"only for the phone").await.unwrap();

    let records = crate::Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let new_pair = on_tablet.circle().pair(&sakura.id()).unwrap();
    let mut letters = Vec::new();
    for _ in 0..40 {
        letters = records.letters(&new_pair, &tablet.endpoint()).await;
        if !letters.is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert!(!letters.is_empty(), "the letter is there for whoever holds the new pair");
    assert!(records.letters(&stolen, &tablet.endpoint()).await.is_empty(), "and nothing is under the pair the laptop knew");
}

#[tokio::test]
async fn a_letter_kept_for_later_is_a_success_and_arrives_once() {
    let testnet = n0_mainline::Testnet::new(5).await.unwrap();
    let dht = Settings {
        relays: Relays::None,
        proxy: Default::default(),
        direct_too: false,
        dht: true,
        bootstrap: testnet.bootstrap.clone(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    };
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let on_phone = Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &dht).await.unwrap();
    let haru_list = haru.list(vec![entry(&tablet, "Tablet")]);
    let half = on_phone.circle().half();
    on_phone.shared.change(|circle| circle.add("Haru".into(), haru_list.clone(), half, None, None));
    assert!(on_phone.circle().pair(&haru.id()).is_none(), "Haru's half has not come yet");
    on_phone.post(haru.id(), b"see you").await.expect("kept for later is a success");

    let on_tablet = Node::start(&tablet, Saved::new(Some(haru_list), Circle::default()), &dht).await.unwrap();
    let mine = on_tablet.circle().half();
    on_tablet.shared.change(|circle| circle.add("Sakura".into(), on_phone.own_list().unwrap(), mine, None, Some(half)));
    on_phone.shared.change(|circle| circle.learn_keys(&haru.id(), *on_tablet.circle().finding(), mine));
    on_phone.learn(on_tablet.addr());
    on_tablet.learn(on_phone.addr());
    on_phone.catch_up().await;
    let mut got = Vec::new();
    while let Ok(Some((_, Message::Letter { body, .. }))) =
        tokio::time::timeout(Duration::from_millis(1500), on_tablet.next_message()).await
    {
        got.push(body);
    }
    assert_eq!(got, vec![b"see you".to_vec()], "delivered once, without a second post");
}

#[tokio::test]
async fn the_transport_takes_a_hybrid_post_quantum_key_exchange() {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![entry(&device, "Phone")]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::new()), &local()).await.unwrap();
    let hybrid_only = rustls::crypto::CryptoProvider {
        kx_groups: vec![rustls::crypto::aws_lc_rs::kx_group::X25519MLKEM768],
        ..rustls::crypto::aws_lc_rs::default_provider()
    };
    let dialler =
        Endpoint::builder(presets::Minimal).crypto_provider(Arc::new(hybrid_only)).relay_mode(RelayMode::Disabled).bind().await.unwrap();
    let connected = tokio::time::timeout(Duration::from_secs(10), dialler.connect(node.addr(), ALPN)).await.unwrap();
    assert!(connected.is_ok(), "a dialler that offers only X25519MLKEM768 gets through: {:?}", connected.err());
}

#[tokio::test]
async fn closing_stops_the_background_work_while_the_node_is_still_held() {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![entry(&device, "Phone")]);
    let settings = Settings { pkarr: Vec::new(), nostr: vec!["ws://127.0.0.1:9".into()], lan: true, ..local() };
    let node = Node::start(&device, Saved::new(Some(list), Circle::default()), &settings).await.unwrap();
    let records = Arc::downgrade(&node.records().expect("records on Nostr"));
    let tasks: Vec<tokio::task::AbortHandle> = node.tasks.lock().unwrap().clone();
    assert!(tasks.len() >= 5);
    node.close().await;
    until("every background task ended", || tasks.iter().all(tokio::task::AbortHandle::is_finished)).await;
    until("the boards are let go", || records.upgrade().is_none()).await;
    assert!(!node.has_dht());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_room_is_found_through_friends_when_no_board_has_it() {
    let start = |identity: &Identity, device: &Device| {
        let list = identity.list(vec![entry(device, "Device")]);
        let device = device.clone();
        async move { Node::start(&device, Saved::new(Some(list), Circle::default()), &local()).await.unwrap() }
    };
    let (mio, mio_phone) = (Identity::generate(), Device::generate());
    let (kai, kai_phone) = (Identity::generate(), Device::generate());
    let (rin, rin_phone) = (Identity::generate(), Device::generate());
    let (on_mio, on_kai, on_rin) = (start(&mio, &mio_phone).await, start(&kai, &kai_phone).await, start(&rin, &rin_phone).await);
    befriend(&on_mio, &on_kai, kai.id(), mio.id()).await;
    befriend(&on_kai, &on_rin, rin.id(), kai.id()).await;
    assert!(on_kai.records().is_none(), "no board at all");
    let key = crate::RecordKey::room("chess", "blue otter");
    let wrong = crate::RecordKey::room("chess", "red otter");

    let host = crate::room::Room::host(on_mio.clone(), "Mio".into(), key.secret()).await.unwrap();
    assert_eq!(on_kai.find_room(&key).await, Some(on_mio.id()), "the host answers its friend");
    assert_eq!(on_kai.find_room(&wrong).await, None);
    let kaito = crate::room::Room::join(on_kai.clone(), on_mio.id(), "Kaito".into(), key.secret()).await.unwrap();
    assert_eq!(on_rin.find_room(&key).await, Some(on_mio.id()), "a member answers for the host");
    let rinne = crate::room::Room::join(on_rin.clone(), on_mio.id(), "Rin".into(), key.secret()).await.unwrap();
    until("Rin in the roster", || host.members().len() == 3).await;

    for room in [&rinne, &kaito, &host] {
        room.close();
    }
    assert_eq!(on_rin.find_room(&key).await, None, "a closed room is not offered");
}
