use std::{sync::Arc, time::Duration};

use burrow::{
    Presence, Relays, Settings,
    app::{self, App, BurrowEvent, BurrowEvents, Config, MemoryStorage, Opening, Retention},
};
use tokio::{sync::mpsc, time::timeout};

struct Collect(mpsc::UnboundedSender<BurrowEvent>);

impl BurrowEvents for Collect {
    fn event(&self, event: BurrowEvent) {
        let _ = self.0.send(event);
    }
}

type Heard = mpsc::UnboundedReceiver<BurrowEvent>;

async fn person(name: &str) -> (Arc<App>, Heard) {
    let settings = Settings { relays: Relays::None, dht: false, pkarr: Vec::new(), nostr: Vec::new(), lan: false, ..Settings::default() };
    let config = Config { settings, retention: Retention::default(), ..Config::default() };
    let (sender, heard) = mpsc::unbounded_channel();
    let opening = app::open(Arc::new(MemoryStorage::default()), Arc::new(Collect(sender)), config).await.unwrap();
    let Opening::NeedsSetup(setup) = opening else { panic!("a fresh storage needs setup") };
    let (app, _) = setup.create("Phone".into(), true).await.unwrap();
    app.set_profile(name.into(), [("test.animal".to_string(), "fox".to_string())].into()).await.unwrap();
    (app, heard)
}

async fn hears(heard: &mut Heard, from: &str, wanted: &Presence) {
    timeout(Duration::from_secs(20), async {
        loop {
            match heard.recv().await.expect("events go on") {
                BurrowEvent::Presence { person, presence, .. } if person == from && presence == *wanted => return,
                _ => {}
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("{from} never said {wanted:?}"));
}

fn active(room: &str) -> Presence {
    Presence::Active { activity: b"kart night".to_vec(), room: Some(room.into()) }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn new_friends_learn_each_others_presence_set_before_the_friendship() {
    let (mac, mut mac_heard) = person("Mac").await;
    let (phone, mut phone_heard) = person("Phone").await;
    mac.network().learn(phone.network().addr());
    phone.network().learn(mac.network().addr());
    mac.set_presence(active("mac-room"), Some(active("mac-room"))).unwrap();
    phone.set_presence(active("phone-room"), Some(active("phone-room"))).unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;

    phone.request(&mac.invite().unwrap()).await.unwrap();
    let asking = phone.me().unwrap().person;
    timeout(Duration::from_secs(20), async {
        loop {
            if let Some(BurrowEvent::Request { .. }) = mac_heard.recv().await {
                return;
            }
        }
    })
    .await
    .unwrap();
    mac.accept(&asking).await.unwrap();
    hears(&mut phone_heard, &mac.me().unwrap().person, &active("mac-room")).await;
    hears(&mut mac_heard, &asking, &active("phone-room")).await;
    mac.close().await.unwrap();
    phone.close().await.unwrap();
}
