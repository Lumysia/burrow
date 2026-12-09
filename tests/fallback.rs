use std::{sync::Arc, time::Duration};

use burrow::{
    Relays, Settings,
    app::{self, App, BurrowEvent, BurrowEvents, Config, InboxEntryKind, MemoryStorage, Opening, Retention},
};
use nostr_sdk::local_relay::LocalRelay;
use tokio::{sync::mpsc, time::timeout};

struct Collect(mpsc::UnboundedSender<BurrowEvent>);

impl BurrowEvents for Collect {
    fn event(&self, event: BurrowEvent) {
        let _ = self.0.send(event);
    }
}

type Heard = mpsc::UnboundedReceiver<BurrowEvent>;

fn config(board: &str) -> Config {
    let settings =
        Settings { relays: Relays::None, dht: false, pkarr: Vec::new(), nostr: vec![board.into()], lan: false, ..Settings::default() };
    Config { settings, retention: Retention::default(), ..Config::default() }
}

async fn open(storage: &Arc<MemoryStorage>, board: &str) -> (Opening, Heard) {
    let (sender, heard) = mpsc::unbounded_channel();
    (app::open(storage.clone(), Arc::new(Collect(sender)), config(board)).await.unwrap(), heard)
}

async fn person(name: &str, board: &str) -> (Arc<MemoryStorage>, Arc<App>, Heard) {
    let storage = Arc::new(MemoryStorage::default());
    let (Opening::NeedsSetup(setup), heard) = open(&storage, board).await else { panic!("a fresh storage needs setup") };
    let (app, _) = setup.create("Phone".into(), true).await.unwrap();
    app.set_profile(name.into(), [("test.animal".to_string(), "fox".to_string())].into()).await.unwrap();
    (storage, app, heard)
}

async fn until(heard: &mut Heard, wanted: impl Fn(&BurrowEvent) -> bool) {
    timeout(Duration::from_secs(30), async { while !wanted(&heard.recv().await.expect("events go on")) {} }).await.expect("the event came");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_short_message_to_a_friend_who_is_away_also_goes_as_a_letter_and_shows_once() {
    let nostr = LocalRelay::new();
    nostr.run().await.unwrap();
    let board = nostr.url().await.to_string();
    let (sakura_storage, sakura, mut sakura_heard) = person("Sakura", &board).await;
    let (haru_storage, haru, mut haru_heard) = person("Haru", &board).await;
    sakura.network().learn(haru.network().addr());
    haru.network().learn(sakura.network().addr());
    sakura.request(&haru.invite().unwrap()).await.unwrap();
    until(&mut haru_heard, |e| matches!(e, BurrowEvent::Request { .. })).await;
    haru.accept(&sakura.me().unwrap().person).await.unwrap();
    until(&mut sakura_heard, |e| matches!(e, BurrowEvent::Accepted { .. })).await;
    let (sakura_id, haru_id) = (sakura.me().unwrap().person, haru.me().unwrap().person);
    haru.close().await.unwrap();
    drop(haru);

    let sent = sakura.send(&haru_id, "back at six".into(), None, Vec::new()).await.unwrap();
    tokio::time::sleep(Duration::from_secs(34)).await;
    sakura.close().await.unwrap();
    drop(sakura);

    let (Opening::Ready(haru), _) = open(&haru_storage, &board).await else { panic!("haru opens again") };
    haru.catch_up().await;
    let shown = haru.messages(&sakura_id, None, 10).await.unwrap();
    assert_eq!(shown.len(), 1, "{shown:?}");
    assert_eq!((shown[0].id.clone(), shown[0].text.as_str(), shown[0].kind), (sent.id.clone(), "back at six", InboxEntryKind::Direct));

    let (Opening::Ready(sakura), _) = open(&sakura_storage, &board).await else { panic!("sakura opens again") };
    sakura.network().learn(haru.network().addr());
    haru.network().learn(sakura.network().addr());
    sakura.catch_up().await;
    timeout(Duration::from_secs(20), async {
        while !sakura.messages(&haru_id, None, 10).await.unwrap().iter().any(|e| e.id == sent.id && e.delivered) {
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    })
    .await
    .expect("the message itself arrives and turns delivered");
    assert_eq!(haru.messages(&sakura_id, None, 10).await.unwrap().len(), 1, "the letter and the message show once");
    sakura.close().await.unwrap();
    haru.close().await.unwrap();
}
