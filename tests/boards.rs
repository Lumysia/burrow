use std::{sync::Arc, time::Duration};

use burrow::{
    PersonId, Relays, Settings,
    app::{self, App, BurrowEvent, BurrowEvents, Config, MemoryStorage, Opening, Retention},
};
use n0_mainline::Testnet;
use nostr_sdk::local_relay::LocalRelay;
use tokio::{sync::mpsc, time::timeout};

struct Collect(mpsc::UnboundedSender<BurrowEvent>);

impl BurrowEvents for Collect {
    fn event(&self, event: BurrowEvent) {
        let _ = self.0.send(event);
    }
}

type Heard = mpsc::UnboundedReceiver<BurrowEvent>;

async fn person(name: &str, settings: &Settings) -> (Arc<App>, Heard) {
    let config = Config { settings: settings.clone(), retention: Retention::default(), ..Config::default() };
    let (sender, heard) = mpsc::unbounded_channel();
    let opening = app::open(Arc::new(MemoryStorage::default()), Arc::new(Collect(sender)), config).await.unwrap();
    let Opening::NeedsSetup(setup) = opening else { panic!("a fresh storage needs setup") };
    let (app, _) = setup.create("Phone".into(), true).await.unwrap();
    app.set_profile(name.into(), [("test.animal".to_string(), "fox".to_string())].into()).await.unwrap();
    (app, heard)
}

async fn until(heard: &mut Heard, wanted: impl Fn(&BurrowEvent) -> bool) {
    timeout(Duration::from_secs(60), async {
        loop {
            if wanted(&heard.recv().await.expect("events go on")) {
                return;
            }
        }
    })
    .await
    .expect("the event came");
}

async fn retry<T>(what: &str, mut attempt: impl AsyncFnMut() -> Result<T, burrow::Error>) -> T {
    timeout(Duration::from_secs(60), async {
        loop {
            match attempt().await {
                Ok(found) => return found,
                Err(_) => tokio::time::sleep(Duration::from_millis(500)).await,
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("{what}"))
}

async fn strangers_meet_through_the_board_alone(settings: Settings) {
    let (ada, mut ada_heard) = person("Ada", &settings).await;
    let (bo, mut bo_heard) = person("Bo", &settings).await;
    let (cy, _) = person("Cy", &settings).await;
    let invite = bo.invite().unwrap();
    retry("a request through the invite's records", async || ada.request(&invite).await).await;
    until(&mut bo_heard, |e| matches!(e, BurrowEvent::Request { .. })).await;
    bo.accept(&ada.me().unwrap().person).await.unwrap();
    until(&mut ada_heard, |e| matches!(e, BurrowEvent::Accepted { .. })).await;

    let code = PersonId::from_text(&bo.me().unwrap().person).unwrap().friend_code();
    let found = retry("Bo found by friend code", async || cy.find_by_code(&code).await).await;
    assert_eq!(found.name, "Bo");
    for app in [ada, bo, cy] {
        app.close().await.unwrap();
    }
}

fn alone() -> Settings {
    Settings { relays: Relays::None, lan: false, dht: false, pkarr: Vec::new(), nostr: Vec::new(), ..Settings::default() }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn everything_on_a_board_works_with_the_dht_alone() {
    let testnet = Testnet::new(5).await.unwrap();
    strangers_meet_through_the_board_alone(Settings { dht: true, bootstrap: testnet.bootstrap.clone(), ..alone() }).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn everything_on_a_board_works_with_nostr_alone() {
    let nostr = LocalRelay::new();
    nostr.run().await.unwrap();
    strangers_meet_through_the_board_alone(Settings { pkarr: Vec::new(), nostr: vec![nostr.url().await.to_string()], ..alone() }).await;
}
