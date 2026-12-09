use std::{sync::Arc, time::Duration};

use burrow::{
    PersonId, Relays, Settings,
    app::{self, App, BurrowEvent, BurrowEvents, Config, MemoryStorage, Opening, Retention},
};
use n0_mainline::Testnet;
use tokio::{sync::mpsc, time::timeout};

struct Collect(mpsc::UnboundedSender<BurrowEvent>);

impl BurrowEvents for Collect {
    fn event(&self, event: BurrowEvent) {
        let _ = self.0.send(event);
    }
}

async fn person(name: &str, animal: &str, bootstrap: &[String]) -> (Arc<App>, mpsc::UnboundedReceiver<BurrowEvent>) {
    let settings = Settings {
        relays: Relays::None,
        dht: true,
        bootstrap: bootstrap.to_vec(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        ..Settings::default()
    };
    let config = Config { settings, retention: Retention::default(), ..Config::default() };
    let (sender, heard) = mpsc::unbounded_channel();
    let opening = app::open(Arc::new(MemoryStorage::default()), Arc::new(Collect(sender)), config).await.unwrap();
    let Opening::NeedsSetup(setup) = opening else { panic!("a fresh storage needs setup") };
    let (app, _) = setup.create("Phone".into(), true).await.unwrap();
    app.set_profile(name.into(), [("test.animal".to_string(), animal.to_string())].into()).await.unwrap();
    (app, heard)
}

fn code_of(app: &App) -> String {
    PersonId::from_text(&app.me().unwrap().person).unwrap().friend_code()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_friend_code_finds_the_person_and_a_request_follows() {
    let testnet = Testnet::new(5).await.unwrap();
    let (ada, _ada_heard) = person("Ada", "otter", &testnet.bootstrap).await;
    let (bo, mut bo_heard) = person("Bo", "fox", &testnet.bootstrap).await;
    ada.network().learn(bo.network().addr());
    let code = code_of(&bo);
    let typed = code.to_lowercase().replace('-', " ");
    let found = timeout(Duration::from_secs(60), async {
        loop {
            match ada.find_by_code(&typed).await {
                Ok(found) => return found,
                Err(_) => tokio::time::sleep(Duration::from_millis(500)).await,
            }
        }
    })
    .await
    .expect("the card was published");
    assert_eq!(
        (found.person.as_str(), found.name.as_str(), found.fields.get("test.animal").map(String::as_str)),
        (bo.me().unwrap().person.as_str(), "Bo", Some("fox"))
    );
    assert!(ada.find_by_code(&code_of(&ada)).await.is_err(), "not oneself");
    let other = match code.strip_prefix('0') {
        Some(rest) => format!("1{rest}"),
        None => format!("0{}", &code[1..]),
    };
    assert!(ada.find_by_code(&other).await.is_err());
    assert!(ada.find_by_code("1234-5678-9012").await.is_err());

    ada.request(&found.invite).await.unwrap();
    let asking = timeout(Duration::from_secs(30), async {
        loop {
            if let Some(BurrowEvent::Request { .. }) = bo_heard.recv().await {
                return;
            }
        }
    })
    .await;
    assert!(asking.is_ok(), "the request arrived");
    ada.close().await.unwrap();
    bo.close().await.unwrap();
}
