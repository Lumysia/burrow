use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

use burrow::{Circle, Device, DeviceEntry, Identity, LETTER_AFTER, Node, Relays, Saved, Settings};
use tokio::time::{sleep, timeout};

const IDLE_FOR: Duration = Duration::from_secs(LETTER_AFTER.as_secs() + 3);
const BUSY_LIMIT: Duration = Duration::from_secs(LETTER_AFTER.as_secs() * 3);

fn settings() -> Settings {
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

async fn person() -> (Identity, Arc<Node>) {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::new()), &settings()).await.unwrap();
    node.hold_recovery_key(&identity);
    (identity, node)
}

async fn befriend(a: &(Identity, Arc<Node>), b: &(Identity, Arc<Node>)) {
    a.1.learn(b.1.addr());
    b.1.learn(a.1.addr());
    a.1.request(&b.1.invite().unwrap(), "A".into()).await.unwrap();
    b.1.next_message().await.unwrap();
    b.1.accept(a.0.id(), "B".into()).await.unwrap();
    a.1.next_message().await.unwrap();
}

async fn link(keeper: &Arc<Node>, identity: &Identity, everyone: &[&Arc<Node>], hand_over: bool) -> (Arc<Node>, Option<Identity>) {
    let device = Device::generate();
    let fresh = Node::start(&device, Saved::new(None, Circle::new()), &settings()).await.unwrap();
    for node in everyone {
        node.learn(fresh.addr());
        fresh.learn(node.addr());
    }
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = offer.link("burrow-test");
    let (linking, meeting) =
        tokio::join!(async { timeout(Duration::from_secs(30), keeper.link_device(&target)).await.unwrap().unwrap() }, async {
            timeout(Duration::from_secs(30), joining.meet()).await.unwrap().unwrap()
        });
    let me = device.public();
    let (list, root) = tokio::join!(linking.confirm(keeper, identity, "Laptop".into(), hand_over), async {
        let joined = meeting.joined(&me).await.unwrap();
        fresh.adopt(&joined).await.unwrap();
        meeting.live().await.unwrap();
        if joined.keeper {
            let handover = meeting.handover(&joined, &me).await.unwrap();
            meeting.taken(&fresh, &handover).await.unwrap();
            Some(handover.identity)
        } else {
            None
        }
    });
    list.unwrap();
    (fresh, root)
}

fn drain(nodes: &[&Arc<Node>]) {
    for node in nodes {
        let reading = (*node).clone();
        tokio::spawn(async move { while reading.next_message().await.is_some() {} });
    }
}

struct Watch {
    name: &'static str,
    node: Arc<Node>,
    saves: Arc<AtomicUsize>,
}

fn watch(nodes: &[(&'static str, &Arc<Node>)]) -> Vec<Watch> {
    nodes
        .iter()
        .map(|(name, node)| {
            let saves = Arc::new(AtomicUsize::new(0));
            let (counting, counted) = ((*node).clone(), saves.clone());
            tokio::spawn(async move {
                loop {
                    counting.next_saved().await;
                    counted.fetch_add(1, Ordering::Relaxed);
                }
            });
            Watch { name, node: (*node).clone(), saves }
        })
        .collect()
}

async fn quiet_window(watched: &[Watch]) -> Result<(), String> {
    let opened: Vec<u64> = watched.iter().map(|w| w.node.sessions_opened()).collect();
    for w in watched {
        w.saves.store(0, Ordering::Relaxed);
    }
    sleep(Duration::from_secs(10)).await;
    for (w, before) in watched.iter().zip(opened) {
        let saves = w.saves.load(Ordering::Relaxed);
        let sessions = w.node.sessions_opened() - before;
        if saves > 3 || sessions > 1 {
            return Err(format!("{} saved {saves} times and opened {sessions} sessions in ten idle seconds", w.name));
        }
    }
    Ok(())
}

fn activity(watched: &[Watch]) -> Vec<u64> {
    watched.iter().map(|w| w.saves.load(Ordering::Relaxed) as u64 + w.node.sessions_opened()).collect()
}

async fn settle(watched: &[Watch]) {
    let started = Instant::now();
    let mut seen = activity(watched);
    let mut changed_at = Instant::now();
    while changed_at.elapsed() < IDLE_FOR {
        sleep(Duration::from_millis(250)).await;
        let now = activity(watched);
        if let Some(busy) = (0..now.len()).find(|&i| now[i] != seen[i]) {
            seen = now;
            changed_at = Instant::now();
            assert!(started.elapsed() < BUSY_LIMIT, "still busy after {BUSY_LIMIT:?}: {}", watched[busy].name);
        }
    }
}

async fn assert_quiet(watched: &[Watch]) {
    settle(watched).await;
    for _ in 0..2 {
        quiet_window(watched).await.expect("once settled, it stays quiet");
    }
}

async fn interrupted(keeper: &Arc<Node>, identity: &Identity, everyone: &[&Arc<Node>]) {
    let device = Device::generate();
    let fresh = Node::start(&device, Saved::new(None, Circle::new()), &settings()).await.unwrap();
    for node in everyone {
        node.learn(fresh.addr());
        fresh.learn(node.addr());
    }
    let (offer, joining) = fresh.offer_link().await.unwrap();
    let target = offer.link("burrow-test");
    let (linking, meeting) = tokio::join!(keeper.link_device(&target), joining.meet());
    let (linking, meeting) = (linking.unwrap(), meeting.unwrap());
    let me = device.public();
    let (confirmed, _) = tokio::join!(linking.confirm(keeper, identity, "TV".into(), true), async {
        let joined = meeting.joined(&me).await.unwrap();
        drop(meeting);
        fresh.close().await;
        joined
    });
    assert!(confirmed.is_err(), "the new device went away before it took the snapshot");
}

#[tokio::test]
async fn a_keeper_handover_with_a_friend_settles_quietly() {
    let t1 = person().await;
    let ty = person().await;
    befriend(&t1, &ty).await;
    drain(&[&t1.1, &ty.1]);
    let (t2, _) = link(&t1.1, &t1.0, &[&t1.1, &ty.1], false).await;
    drain(&[&t2]);
    sleep(Duration::from_secs(3)).await;
    let (t3, root) = link(&t1.1, &t1.0, &[&t1.1, &ty.1, &t2], true).await;
    drain(&[&t3]);
    t3.hold_recovery_key(&root.expect("the new keeper holds the root"));
    assert_quiet(&watch(&[("t1", &t1.1), ("t2", &t2), ("t3", &t3), ("ty", &ty.1)])).await;
}

#[tokio::test]
async fn removing_devices_with_a_friend_settles_quietly() {
    let mira = person().await;
    let tamsin = person().await;
    befriend(&mira, &tamsin).await;
    drain(&[&mira.1, &tamsin.1]);
    let (laptop, _) = link(&mira.1, &mira.0, &[&mira.1, &tamsin.1], false).await;
    let (tablet, _) = link(&mira.1, &mira.0, &[&mira.1, &tamsin.1, &laptop], false).await;
    drain(&[&laptop, &tablet]);
    interrupted(&mira.1, &mira.0, &[&mira.1, &tamsin.1, &laptop, &tablet]).await;
    let gone = tablet.id();
    tablet.close().await;
    let fewer = mira.1.own_list().unwrap().changed(&mira.0, |d| d.retain(|e| e.device.endpoint != gone));
    mira.1.set_list(fewer).await.unwrap();
    assert_quiet(&watch(&[("phone", &mira.1), ("laptop", &laptop), ("tamsin", &tamsin.1)])).await;
}

#[tokio::test]
async fn unread_messages_after_handovers_and_a_removal_settle_quietly() {
    let mira = person().await;
    let tamsin = person().await;
    let joss = person().await;
    befriend(&mira, &tamsin).await;
    befriend(&mira, &joss).await;
    befriend(&joss, &tamsin).await;
    drain(&[&mira.1, &tamsin.1, &joss.1]);
    let (laptop, _) = link(&mira.1, &mira.0, &[&mira.1, &tamsin.1, &joss.1], false).await;
    drain(&[&laptop]);
    let (tablet, root) = link(&mira.1, &mira.0, &[&mira.1, &tamsin.1, &joss.1, &laptop], true).await;
    drain(&[&tablet]);
    let root = root.unwrap();
    interrupted(&tablet, &root, &[&mira.1, &tamsin.1, &joss.1, &laptop]).await;
    let (tv, root) = link(&tablet, &root, &[&mira.1, &tamsin.1, &joss.1, &laptop, &tablet], true).await;
    drain(&[&tv]);
    let root = root.unwrap();
    tv.hold_recovery_key(&root);
    let gone = tablet.id();
    tablet.close().await;
    let fewer = tv.own_list().unwrap().changed(&root, |d| d.retain(|e| e.device.endpoint != gone));
    tv.set_list(fewer).await.unwrap();
    for n in 0..10 {
        tv.send_direct(tamsin.0.id(), &format!("hello {n}"), None, Vec::new()).await.unwrap();
        tv.send_direct(joss.0.id(), &format!("hi {n}"), None, Vec::new()).await.unwrap();
    }
    tamsin.1.send_direct(mira.0.id(), "back", None, Vec::new()).await.unwrap();
    assert_quiet(&watch(&[("phone", &mira.1), ("laptop", &laptop), ("tv", &tv), ("tamsin", &tamsin.1), ("joss", &joss.1)])).await;
}
