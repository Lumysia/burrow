#![allow(dead_code)]

use std::{sync::Arc, time::Duration};

use burrow::{
    Relays, Settings,
    app::{self, App, BurrowEvent, BurrowEvents, BurrowLinkUi, Config, MemoryStorage, Opening, Retention},
};
use tokio::{sync::mpsc, time::timeout};

pub struct Collect(pub mpsc::UnboundedSender<BurrowEvent>);

impl BurrowEvents for Collect {
    fn event(&self, event: BurrowEvent) {
        let _ = self.0.send(event);
    }
}

pub struct Heard(pub mpsc::UnboundedReceiver<BurrowEvent>);

impl Heard {
    pub async fn until<T>(&mut self, mut wanted: impl FnMut(&BurrowEvent) -> Option<T>) -> T {
        timeout(Duration::from_secs(20), async {
            loop {
                let event = self.0.recv().await.expect("events go on");
                if let Some(found) = wanted(&event) {
                    return found;
                }
            }
        })
        .await
        .expect("the event came")
    }
}

pub fn config(retention: Retention) -> Config {
    Config {
        settings: Settings {
            relays: Relays::None,
            dht: false,
            pkarr: Vec::new(),
            nostr: Vec::new(),
            lan: false,
            mail_relays: Vec::new(),
            ..Settings::default()
        },
        retention,
        ..Config::default()
    }
}

pub async fn open(storage: &Arc<MemoryStorage>, retention: Retention) -> (Opening, Heard) {
    let (sender, heard) = mpsc::unbounded_channel();
    let opening = app::open(storage.clone(), Arc::new(Collect(sender)), config(retention)).await.unwrap();
    (opening, Heard(heard))
}

pub async fn person(label: &str) -> (Arc<MemoryStorage>, Arc<App>, Heard) {
    let storage = Arc::new(MemoryStorage::default());
    let (Opening::NeedsSetup(setup), heard) = open(&storage, Retention::default()).await else { panic!("a fresh storage needs setup") };
    let (app, phrase) = setup.create(label.into(), true).await.unwrap();
    app.set_profile(label.into(), [("test.animal".to_string(), " Otter".to_string())].into()).await.unwrap();
    assert_eq!(phrase.split_whitespace().count(), 24);
    (storage, app, heard)
}

pub async fn second_device(keeper: &Arc<App>) -> (Arc<MemoryStorage>, Arc<App>, Heard) {
    let storage = Arc::new(MemoryStorage::default());
    let (Opening::NeedsSetup(setup), heard) = open(&storage, Retention::default()).await else { panic!("a fresh storage needs setup") };
    let (code, mut shown) = mpsc::unbounded_channel();
    let (words, _new_words) = mpsc::unbounded_channel();
    let joining = tokio::spawn(async move { setup.link_this_device(Arc::new(Link { code: Some(code), words })).await });
    let link = shown.recv().await.unwrap();
    let (words, _keeper_words) = mpsc::unbounded_channel();
    keeper.add_device(&link, "Laptop".into(), None, false, Arc::new(Link { code: None, words })).await.unwrap();
    let app = joining.await.unwrap().unwrap();
    introduce(&[keeper, &app]);
    (storage, app, heard)
}

pub fn introduce(apps: &[&Arc<App>]) {
    for a in apps {
        for b in apps {
            if !Arc::ptr_eq(a, b) {
                a.network().learn(b.network().addr());
            }
        }
    }
}

pub async fn befriend(a: &Arc<App>, b: &Arc<App>, b_heard: &mut Heard, a_heard: &mut Heard) {
    a.request(&b.invite().unwrap()).await.unwrap();
    let asking = b_heard.until(|e| matches!(e, BurrowEvent::Request { .. }).then(|| a.me().unwrap().person)).await;
    b.accept(&asking).await.unwrap();
    a_heard.until(|e| matches!(e, BurrowEvent::Accepted { .. }).then_some(())).await;
    let name = |app: &Arc<App>| app.own_profile().unwrap().name;
    let named = |app: &Arc<App>, other: &Arc<App>| {
        let id = other.me().unwrap().person;
        app.friends().into_iter().find(|f| f.person == id).unwrap().name
    };
    assert_eq!(named(a, b), name(b), "the asker knows the friend by the friend's own name");
    assert_eq!(named(b, a), name(a), "and the friend knows the asker by the asker's");
    a.rename_friend(&b.me().unwrap().person, "Best friend".into()).unwrap();
    assert_eq!(named(a, b), "Best friend", "a local name stays local");
    assert_eq!(named(b, a), name(a));
}

pub struct Link {
    pub code: Option<mpsc::UnboundedSender<String>>,
    pub words: mpsc::UnboundedSender<Vec<String>>,
}

#[async_trait::async_trait]
impl BurrowLinkUi for Link {
    fn show_code(&self, _code: String, link: String) {
        let _ = self.code.as_ref().expect("only the new device shows a code").send(link);
    }

    async fn confirm_words(&self, words: Vec<String>) -> bool {
        let _ = self.words.send(words);
        true
    }
}
