use std::{sync::Arc, time::Duration};

use burrow::{
    Relays, Settings,
    app::{self, App, BurrowEvent, BurrowEvents, Config, MemoryStorage, Opening, Retention},
    groups::Role,
};
use tokio::{sync::mpsc, time::timeout};

struct Collect(mpsc::UnboundedSender<BurrowEvent>);

impl BurrowEvents for Collect {
    fn event(&self, event: BurrowEvent) {
        let _ = self.0.send(event);
    }
}

struct Heard(mpsc::UnboundedReceiver<BurrowEvent>);

impl Heard {
    async fn until<T>(&mut self, mut wanted: impl FnMut(&BurrowEvent) -> Option<T>) -> T {
        timeout(Duration::from_secs(30), async {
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

    async fn group_line(&mut self, group: &str) -> (String, String) {
        let conversation = format!("group-{group}");
        self.until(|event| match event {
            BurrowEvent::Message { person, entry, .. } if person == &conversation => Some((entry.author.clone(), entry.text.clone())),
            _ => None,
        })
        .await
    }
}

fn config() -> Config {
    Config {
        settings: Settings { relays: Relays::None, dht: false, nostr: Vec::new(), lan: false, ..Settings::default() },
        retention: Retention::default(),
        ..Config::default()
    }
}

async fn open(storage: &Arc<MemoryStorage>) -> (Opening, Heard) {
    let (sender, heard) = mpsc::unbounded_channel();
    let opening = app::open(storage.clone(), Arc::new(Collect(sender)), config()).await.unwrap();
    (opening, Heard(heard))
}

async fn person(label: &str) -> (Arc<MemoryStorage>, Arc<App>, Heard) {
    let storage = Arc::new(MemoryStorage::default());
    let (Opening::NeedsSetup(setup), heard) = open(&storage).await else { panic!("a fresh storage needs setup") };
    let (app, _) = setup.create(label.into(), true).await.unwrap();
    (storage, app, heard)
}

fn introduce(apps: &[&Arc<App>]) {
    for a in apps {
        for b in apps {
            if !Arc::ptr_eq(a, b) {
                a.network().learn(b.network().addr());
            }
        }
    }
}

async fn befriend(a: &Arc<App>, b: &Arc<App>, a_heard: &mut Heard, b_heard: &mut Heard) {
    a.request(&b.invite().unwrap(), "A".into()).await.unwrap();
    let asking = b_heard.until(|e| matches!(e, BurrowEvent::Request { .. }).then(|| a.me().unwrap().person)).await;
    b.accept(&asking, "B".into()).await.unwrap();
    a_heard.until(|e| matches!(e, BurrowEvent::Accepted { .. }).then_some(())).await;
}

async fn create(app: &Arc<App>, name: &str, members: Vec<String>) -> String {
    timeout(Duration::from_secs(30), async {
        loop {
            match app.create_group(name.into(), members.clone()).await {
                Ok(info) => return info.group,
                Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
            }
        }
    })
    .await
    .expect("friends shared their group keys")
}

async fn joined(heard: &mut Heard) -> String {
    heard
        .until(|e| match e {
            BurrowEvent::GroupJoined { group } => Some(group.clone()),
            _ => None,
        })
        .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn members_who_are_not_friends_talk_while_the_one_who_links_them_is_away() {
    let (_, ada, mut ada_heard) = person("Phone").await;
    let (bo_storage, bo, mut bo_heard) = person("Phone").await;
    let (_, cy, mut cy_heard) = person("Phone").await;
    introduce(&[&ada, &bo, &cy]);
    befriend(&ada, &bo, &mut ada_heard, &mut bo_heard).await;
    befriend(&cy, &bo, &mut cy_heard, &mut bo_heard).await;
    let (ada_id, bo_id, cy_id) = (ada.me().unwrap().person, bo.me().unwrap().person, cy.me().unwrap().person);

    let group = create(&bo, "Trail crew", vec![ada_id.clone(), cy_id.clone()]).await;
    assert_eq!(joined(&mut ada_heard).await, group);
    assert_eq!(joined(&mut cy_heard).await, group);
    assert_eq!(cy.group(&group).await.unwrap().name, "Trail crew");
    assert_eq!(ada.group_members(&group).await.unwrap().iter().filter(|m| m.friend).count(), 1);

    bo.send_to_group(&group, "welcome, both of you".into(), None, Vec::new()).await.unwrap();
    assert_eq!(ada_heard.group_line(&group).await, (bo_id.clone(), "welcome, both of you".into()));
    assert_eq!(cy_heard.group_line(&group).await, (bo_id.clone(), "welcome, both of you".into()));

    bo.close().await.unwrap();
    ada.send_to_group(&group, "hi cy, bo is away".into(), None, Vec::new()).await.unwrap();
    assert_eq!(cy_heard.group_line(&group).await, (ada_id.clone(), "hi cy, bo is away".into()));
    cy.send_to_group(&group, "hi ada".into(), None, Vec::new()).await.unwrap();
    assert_eq!(ada_heard.group_line(&group).await, (cy_id.clone(), "hi ada".into()));

    let (Opening::Ready(bo), mut bo_heard) = open(&bo_storage).await else { panic!("a set-up storage is ready") };
    introduce(&[&ada, &bo, &cy]);
    let mut caught_up = Vec::new();
    while caught_up.len() < 2 {
        caught_up.push(bo_heard.group_line(&group).await.1);
    }
    caught_up.sort();
    assert_eq!(caught_up, ["hi ada", "hi cy, bo is away"]);

    bo.remove_from_group(&group, &cy_id).await.unwrap();
    cy_heard.until(|e| matches!(e, BurrowEvent::GroupLeft { .. }).then_some(())).await;
    assert!(!cy.group(&group).await.unwrap().active);
    bo.set_group_role(&group, &ada_id, Role::Admin).await.unwrap();
    ada_heard.until(|e| matches!(e, BurrowEvent::GroupChanged { .. }).then_some(())).await;
    ada.send_to_group(&group, "just us now".into(), None, Vec::new()).await.unwrap();
    assert_eq!(bo_heard.group_line(&group).await, (ada_id.clone(), "just us now".into()));
    tokio::time::sleep(Duration::from_millis(500)).await;
    let seen = cy.messages(&format!("group-{group}"), None, 50).await.unwrap();
    assert!(seen.iter().all(|entry| entry.text != "just us now"));
    for app in [ada, bo, cy] {
        app.close().await.unwrap();
    }
}
