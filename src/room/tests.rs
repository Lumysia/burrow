use std::sync::Arc;

use tokio::time::timeout;

use super::*;
use crate::{Circle, Device, DeviceEntry, Identity, Relays, Saved, Settings, session::WIRE};

const SECRET: [u8; 32] = [3; 32];

async fn node() -> Arc<Node> {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    Node::start(
        &device,
        Saved::new(Some(list), Circle::default()),
        &Settings {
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
        },
    )
    .await
    .unwrap()
}

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting: {what}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

fn seen(room: &Room) -> Vec<(u16, String, bool, bool)> {
    room.members().into_iter().map(|m| (m.slot, m.name, m.host, m.connected)).collect()
}

fn everyone(connected: bool) -> Vec<(u16, String, bool, bool)> {
    vec![(HOST, "Mio".into(), true, true), (1, "Kaito".into(), false, connected), (2, "Rin".into(), false, connected)]
}

struct Party {
    host_node: Arc<Node>,
    host: Arc<Room>,
    kaito: Arc<Room>,
    rin: Arc<Room>,
}

async fn party() -> Party {
    let host_node = node().await;
    let host = Room::host(host_node.clone(), "Mio".into(), SECRET).await.unwrap();
    let kaito = Room::join(node().await, host_node.addr(), "  Kaito ".into(), SECRET).await.unwrap();
    until("Kaito joined", || host.members().len() == 2).await;
    let rin = Room::join(node().await, host_node.addr(), "Rin".into(), SECRET).await.unwrap();
    until("the roster everywhere", || [&host, &kaito, &rin].iter().all(|r| seen(r) == everyone(true))).await;
    Party { host_node, host, kaito, rin }
}

async fn heard(room: &Room) -> (u16, Vec<u8>) {
    timeout(Duration::from_secs(10), room.next_datagram()).await.expect("a datagram").expect("the room is open")
}

#[tokio::test]
async fn datagrams_reach_one_member_or_everyone() {
    let Party { host, kaito, rin, .. } = party().await;
    assert_eq!((kaito.slot(), rin.slot()), (1, 2));
    let slots = |room: &Room| room.paths().iter().map(|p| (p.slot, p.relay.is_none())).collect::<Vec<_>>();
    assert_eq!(slots(&host), [(1, true), (2, true)], "the host measures each guest, directly here");
    assert_eq!(slots(&kaito), [(HOST, true)], "a guest measures the host it goes through");
    assert!(host.paths().iter().all(|p| p.rtt > Duration::ZERO));
    until("every guest sees each member's link to the host", || {
        [&kaito, &rin].iter().all(|r| r.host_paths().iter().map(|p| p.slot).collect::<Vec<_>>() == [1, 2])
    })
    .await;
    assert_eq!(slots(&host), host.host_paths().iter().map(|p| (p.slot, p.relay.is_none())).collect::<Vec<_>>());

    kaito.send_datagram(2, b"to rin").unwrap();
    assert_eq!(heard(&rin).await, (1, b"to rin".to_vec()));
    rin.send_datagram(HOST, b"to the host").unwrap();
    assert_eq!(heard(&host).await, (2, b"to the host".to_vec()));
    host.send_datagram(1, b"to kaito").unwrap();
    assert_eq!(heard(&kaito).await, (HOST, b"to kaito".to_vec()));

    let big = vec![7u8; 20_000];
    kaito.send_datagram(EVERYONE, &big).unwrap();
    assert_eq!(heard(&host).await, (1, big.clone()));
    assert_eq!(heard(&rin).await, (1, big));
    assert!(timeout(Duration::from_millis(300), kaito.next_datagram()).await.is_err(), "no echo to the sender");
}

#[tokio::test]
async fn streams_go_through_the_host() {
    let Party { host, kaito, rin, .. } = party().await;
    let (mut out, mut back) = kaito.open_stream(2).await.unwrap();
    out.send(b"hello rin").await.unwrap();
    let (from, mut reply, mut incoming) = timeout(Duration::from_secs(10), rin.next_stream()).await.unwrap().unwrap();
    assert_eq!(from, 1);
    assert_eq!(incoming.recv().await.unwrap().unwrap(), b"hello rin");
    reply.send(b"hi kaito").await.unwrap();
    reply.finish().await.unwrap();
    assert_eq!(back.read_all(64).await.unwrap(), b"hi kaito");
    out.finish().await.unwrap();
    assert_eq!(incoming.recv().await.unwrap(), None);

    let (mut out, _) = host.open_stream(2).await.unwrap();
    out.send(b"from the host").await.unwrap();
    let (from, _, mut incoming) = timeout(Duration::from_secs(10), rin.next_stream()).await.unwrap().unwrap();
    assert_eq!((from, incoming.recv().await.unwrap().unwrap()), (HOST, b"from the host".to_vec()));
}

#[tokio::test]
async fn a_guest_without_the_secret_is_turned_away() {
    let host_node = node().await;
    let host = Room::host(host_node.clone(), "Mio".into(), SECRET).await.unwrap();
    assert!(Room::join(node().await, host_node.addr(), "Kaito".into(), [4; 32]).await.is_err());
    assert_eq!(host.members().len(), 1);
}

async fn raw(session: &Session, bytes: &[u8]) {
    let mut stream = session.open_uni().await.unwrap();
    stream.send(bytes).await.unwrap();
    stream.finish().await.unwrap();
}

#[tokio::test]
async fn a_guest_takes_nothing_from_a_host_until_it_proves_the_secret() {
    let host_node = node().await;
    let impostor_list = host_node.own_list().map(Box::new);
    let (sender, mut sessions) = mpsc::channel(4);
    host_node.take_rooms(Some(sender));
    let early = [[UNI_DATAGRAM].as_slice(), &HOST.to_be_bytes(), b"too early"].concat();
    let impostor = tokio::spawn(async move {
        let session = sessions.recv().await.unwrap();
        raw(&session, &early).await;
        let roster = Control::Roster { members: Vec::new(), you: 1, token: [0; 32], host: None };
        raw(&session, &[[UNI_CONTROL].as_slice(), &encode(&roster)].concat()).await;
        let session = sessions.recv().await.unwrap();
        raw(&session, &early).await;
        let roster = Control::Roster { members: Vec::new(), you: 1, token: host_token(&SECRET, &session), host: impostor_list.clone() };
        raw(&session, &[[UNI_CONTROL].as_slice(), &encode(&roster)].concat()).await;
        raw(&session, &[[UNI_DATAGRAM].as_slice(), &HOST.to_be_bytes(), b"in time"].concat()).await;
        session
    });
    let guest_node = node().await;
    assert!(Room::join(guest_node.clone(), host_node.addr(), "Kaito".into(), SECRET).await.is_err());
    let guest = Room::join(guest_node, host_node.addr(), "Kaito".into(), SECRET).await.unwrap();
    assert_eq!(guest.slot(), 1);
    assert_eq!(timeout(Duration::from_secs(10), guest.next_datagram()).await.unwrap().unwrap(), (HOST, b"in time".to_vec()));
    drop(impostor.await.unwrap());
}

#[tokio::test]
async fn a_guest_comes_back_to_its_slot_after_its_link_is_cut() {
    let Party { host, kaito, rin, .. } = party().await;
    let cut = host.shared.session(1).unwrap();
    cut.close(7, b"cut");
    until("a new link", || host.shared.session(1).is_some_and(|s| !Arc::ptr_eq(&s, &cut))).await;
    until("everyone is back", || [&host, &kaito, &rin].iter().all(|r| seen(r) == everyone(true))).await;
    assert!(!kaito.ended());
    kaito.send_datagram(2, b"again").unwrap();
    assert_eq!(heard(&rin).await, (1, b"again".to_vec()));
}

#[tokio::test]
async fn the_host_keeps_the_place_of_a_guest_who_dropped() {
    let Party { host, kaito, .. } = party().await;
    kaito.tasks.lock().unwrap().abort_all();
    kaito.node.close().await;
    until("Kaito shows as away, still in the room", || seen(&host)[1] == (1, "Kaito".into(), false, false)).await;
}

#[tokio::test]
async fn a_guest_who_leaves_frees_its_place_at_once() {
    let Party { host, kaito, rin, .. } = party().await;
    kaito.close();
    let left = async {
        loop {
            match host.next_event().await {
                Some(RoomEvent::Left { slot, .. }) => return slot,
                Some(RoomEvent::Away { .. }) => panic!("leaving is not dropping"),
                Some(_) => {}
                None => panic!("the room closed"),
            }
        }
    };
    assert_eq!(timeout(Duration::from_secs(10), left).await.expect("the host saw Kaito leave"), 1);
    assert_eq!(host.members().len(), 2);
    until("Rin no longer sees Kaito", || rin.members().iter().all(|m| m.slot != 1)).await;
}

#[tokio::test]
async fn an_app_from_before_wire_versions_is_turned_away_by_the_host() {
    let host_node = node().await;
    let host = Room::host(host_node.clone(), "Mio".into(), SECRET).await.unwrap();
    let old = node().await;
    old.speak_wire(None);
    assert!(Room::join(old, host_node.addr(), "Kaito".into(), SECRET).await.is_err());
    assert_eq!(host.members().len(), 1);
}

#[tokio::test]
async fn joining_a_host_on_another_wire_version_says_who_needs_the_update() {
    let older = node().await;
    older.speak_wire(None);
    let _older_room = Room::host(older.clone(), "Mio".into(), SECRET).await.unwrap();
    let joined = Room::join(node().await, older.addr(), "Kaito".into(), SECRET).await;
    assert!(matches!(joined, Err(Error::Outdated(Compat::TheyNeedUpdate))), "{:?}", joined.err());
    let newer = node().await;
    newer.speak_wire(Some((WIRE + 1, WIRE + 1)));
    let _newer_room = Room::host(newer.clone(), "Rin".into(), SECRET).await.unwrap();
    let joined = Room::join(node().await, newer.addr(), "Kaito".into(), SECRET).await;
    assert!(matches!(joined, Err(Error::Outdated(Compat::WeNeedUpdate))), "{:?}", joined.err());
}

#[tokio::test]
async fn a_closed_room_ends_for_its_guests() {
    let Party { host, kaito, host_node, .. } = party().await;
    host.close();
    until("the room ended", || kaito.ended()).await;
    assert!(!seen(&kaito)[0].3);
    let mut events = Vec::new();
    while let Ok(Some(event)) = timeout(Duration::from_millis(100), kaito.next_event()).await {
        events.push(event);
    }
    assert!(events.iter().any(|e| matches!(e, RoomEvent::Ended { .. })), "{events:?}");
    host_node.close().await;
}

#[tokio::test]
async fn a_restarted_host_keeps_the_slots_and_its_guests_come_back() {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let settings = Settings {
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
    };
    let host_node = Node::start(&device, Saved::new(Some(list), Circle::default()), &settings).await.unwrap();
    let saved = host_node.saved();
    let host = Room::host(host_node.clone(), "Mio".into(), SECRET).await.unwrap();
    let (kaito_node, rin_node) = (node().await, node().await);
    let kaito = Room::join(kaito_node.clone(), host_node.addr(), "Kaito".into(), SECRET).await.unwrap();
    until("Kaito joined", || host.members().len() == 2).await;
    let rin = Room::join(rin_node.clone(), host_node.addr(), "Rin".into(), SECRET).await.unwrap();
    until("the roster", || seen(&rin) == everyone(true)).await;
    assert!(host.send_datagram(9, b"nobody").is_err(), "no member in that slot");

    let places = host.members();
    host_node.close().await;
    until("the guests see the host gone", || !kaito.members()[0].connected).await;
    assert!(kaito.send_datagram(EVERYONE, b"anyone?").is_err(), "nothing is sent while the host is away");

    let again = Node::start(&device, saved, &settings).await.unwrap();
    kaito_node.learn(again.addr());
    rin_node.learn(again.addr());
    let host = Room::host_again(again.clone(), "Mio".into(), SECRET, places).await.unwrap();
    until("both back in their old slots", || seen(&host) == everyone(true)).await;
    assert_eq!(kaito.slot(), 1);
    assert_eq!(rin.slot(), 2);
}

#[tokio::test]
async fn a_stranger_finds_the_host_by_the_secret_alone() {
    let testnet = n0_mainline::Testnet::new(5).await.unwrap();
    let settings = Settings {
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
    let start = || async {
        let (identity, device) = (Identity::generate(), Device::generate());
        let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
        Node::start(&device, Saved::new(Some(list), Circle::default()), &settings).await.unwrap()
    };
    let (host_node, stranger) = (start().await, start().await);
    let host = Room::host(host_node.clone(), "Mio".into(), SECRET).await.unwrap();
    let mut joined = None;
    for _ in 0..20 {
        if let Ok(room) = Room::join(stranger.clone(), host_node.id(), "Kaito".into(), SECRET).await {
            joined = Some(room);
            break;
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    assert!(joined.is_some(), "the stranger found the host through the room record");
    until("the host sees the stranger", || host.members().len() == 2).await;
}

async fn said(room: &Room) -> (u16, String, String) {
    timeout(Duration::from_secs(10), async {
        loop {
            if let Some(RoomEvent::Said { slot, name, text, .. }) = room.next_event().await {
                return (slot, name, text);
            }
        }
    })
    .await
    .expect("a line")
}

#[tokio::test]
async fn lines_reach_everyone_in_the_hosts_order_and_a_late_guest_gets_the_last_ones() {
    let Party { host_node, host, kaito, rin } = party().await;
    kaito.say("hi all".into()).await.unwrap();
    for room in [&host, &kaito, &rin] {
        assert_eq!(said(room).await, (1, "Kaito".into(), "hi all".into()), "every member, the sender too");
    }
    host.say("welcome".into()).await.unwrap();
    rin.say("thanks".into()).await.unwrap();
    for room in [&host, &kaito, &rin] {
        assert_eq!(said(room).await.2, "welcome");
        assert_eq!(said(room).await.2, "thanks");
    }
    assert!(kaito.say("x".repeat(MAX_SAY + 1)).await.is_err());

    let late = Room::join(node().await, host_node.addr(), "Sora".into(), SECRET).await.unwrap();
    for text in ["hi all", "welcome", "thanks"] {
        assert_eq!(said(&late).await.2, text, "the backlog, in order");
    }
    rin.ignore(1, true).unwrap();
    kaito.say("ignored by rin".into()).await.unwrap();
    host.say("after".into()).await.unwrap();
    assert_eq!(said(&rin).await.2, "after", "an ignored member's lines are not shown");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_guest_that_vanishes_without_leaving_is_let_go_after_its_place_is_kept() {
    let host_node = node().await;
    let host = Room::host(host_node.clone(), "Mio".into(), SECRET).await.unwrap();
    let addr = host_node.addr();
    let (joined, vanish) = std::sync::mpsc::channel::<()>();
    let (go, gone) = std::sync::mpsc::channel::<()>();
    let guest = std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().unwrap();
        let kept = runtime.block_on(async {
            let room = Room::join(node().await, addr, "Kaito".into(), SECRET).await.unwrap();
            joined.send(()).unwrap();
            room
        });
        gone.recv().unwrap();
        runtime.shutdown_background();
        std::mem::forget(kept);
    });
    tokio::task::spawn_blocking(move || vanish.recv().unwrap()).await.unwrap();
    until("Kaito joined", || host.members().len() == 2).await;
    go.send(()).unwrap();
    tokio::task::spawn_blocking(move || guest.join().unwrap()).await.unwrap();
    let left = async {
        loop {
            match host.next_event().await {
                Some(RoomEvent::Left { name, .. }) => return name,
                Some(_) => {}
                None => panic!("the room closed"),
            }
        }
    };
    let name = timeout(KEEP_PLACE + Duration::from_secs(40), left).await.expect("the host let Kaito go");
    assert_eq!(name, "Kaito");
    assert_eq!(host.members().len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 1)]
async fn the_roster_is_the_first_stream_a_host_opens_to_a_new_guest() {
    let host_node = node().await;
    let _host = Room::host(host_node.clone(), "Mio".into(), SECRET).await.unwrap();
    for name in ["Kaito", "Rin", "Sora"] {
        let guest = node().await;
        let session = Arc::new(guest.dial_room(host_node.addr(), None).await.unwrap());
        send_control(session.clone(), Control::Hello { name: name.into(), token: token(&SECRET, &session) });
        let first = timeout(Duration::from_secs(10), async { session.accept_uni().await.unwrap().recv().await.unwrap().unwrap() });
        let first = first.await.expect("the host opened a stream");
        let roster =
            matches!(first.split_first(), Some((&UNI_CONTROL, rest)) if matches!(crate::strict(rest), Some(Control::Roster { .. })));
        assert!(roster, "the first stream to {name} is the roster, not the chat stream that never ends");
    }
}
