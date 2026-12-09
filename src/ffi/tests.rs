use std::sync::Arc;

use super::{Burrow, BurrowIdentity, BurrowRoom};
use crate::{
    Presence, Relays, Settings,
    app::{self, BurrowEvent, BurrowEvents, Config, MemoryStorage, Opening},
};

struct Quiet;

impl BurrowEvents for Quiet {
    fn event(&self, _: BurrowEvent) {}
}

async fn ready() -> Arc<Burrow> {
    let settings = Settings {
        relays: Relays::None,
        dht: false,
        pkarr: Vec::new(),
        nostr: vec!["ws://127.0.0.1:9".into()],
        lan: false,
        ..Settings::default()
    };
    let config = Config { settings, ..Config::default() };
    let Opening::NeedsSetup(setup) = app::open(Arc::new(MemoryStorage::default()), Arc::new(Quiet), config).await.unwrap() else {
        panic!("a fresh storage needs setup")
    };
    let (app, _) = setup.create("Laptop".into(), true).await.unwrap();
    super::app::wrap(app)
}

fn off_runtime<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> T {
    std::thread::spawn(work).join().expect("no panic without a runtime")
}

#[test]
fn sync_exports_run_without_a_runtime() {
    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
    let (burrow, room) = runtime.block_on(async {
        let burrow = ready().await;
        let room = burrow.room_host("Lobby".into(), vec![7; 32]).await.unwrap();
        (burrow, room)
    });
    let calling = burrow.clone();
    let presence = Presence::Active { activity: b"kart night".to_vec(), room: Some("Lobby".into()) };
    off_runtime(move || {
        let burrow = calling;
        burrow.me().unwrap();
        burrow.friends();
        burrow.requests();
        burrow.sent_requests();
        burrow.set_presence(presence, Some(Presence::Online)).unwrap();
        burrow.set_presence(Presence::Online, None).unwrap();
        burrow.devices();
        let _ = burrow.invite();
        burrow.invites();
        burrow.blocked();
        let _ = burrow.rename_friend(burrow.me().unwrap().person, "Haru".into());
        burrow.set_seeding(burrow.node().seeding());
        let node = burrow.node();
        let saved = node.saved();
        node.friends();
        node.requests();
        let _ = node.set_circle(saved);
        node.hold_recovery_key(BurrowIdentity::generate());
        node.recovering();
        node.is_keeper();
        node.removed();
        node.own_list();
        node.invite("burrow".into());
        node.set_seeding(node.seeding());
        node.stop_linking();
        burrow.public_watch(b"puzzle:3".to_vec()).unwrap().close();
    });
    off_runtime(move || {
        let room: Arc<BurrowRoom> = room;
        room.slot();
        room.members();
        let _ = room.send_datagram(0, vec![1]);
        room.ended();
        room.is_public();
        room.paths();
        room.places();
        let _ = room.set_payload(vec![1]);
        let _ = room.kick(1);
        let _ = room.ignore(1, true);
        room.close();
    });
    runtime.block_on(burrow.close()).unwrap();
}
