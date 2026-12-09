use std::{sync::Arc, time::Duration};

use burrow::{
    Relays, Settings,
    app::{self, App, BurrowEvent, BurrowEvents, Config, MemoryStorage, MomentAudience, MomentInfo, Opening, Retention},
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
        settings: Settings {
            relays: Relays::None,
            dht: false,
            pkarr: Vec::new(),
            nostr: Vec::new(),
            lan: false,
            mail_relays: Vec::new(),
            ..Settings::default()
        },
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
    app.set_profile(label.into(), [("test.animal".to_string(), "fox".to_string())].into()).await.unwrap();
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
    a.request(&b.invite().unwrap()).await.unwrap();
    let asking = b_heard.until(|e| matches!(e, BurrowEvent::Request { .. }).then(|| a.me().unwrap().person)).await;
    b.accept(&asking).await.unwrap();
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
    let map = vec![42u8; 100_000];
    let attached = ada.network().attach(map.clone(), "map.png".into(), "image/png".into()).await.unwrap();
    ada.send_to_group(&group, "the map".into(), None, vec![attached]).await.unwrap();
    let conversation = format!("group-{group}");
    let entry = cy_heard
        .until(|e| match e {
            BurrowEvent::Message { person, entry, .. } if person == &conversation && !entry.attachments.is_empty() => Some(entry.clone()),
            _ => None,
        })
        .await;
    let author = burrow::PersonId::from_text(&entry.author).unwrap();
    assert_eq!(cy.network().fetch_attachment(author, &entry.attachments[0]).await.unwrap(), map);

    let (Opening::Ready(bo), mut bo_heard) = open(&bo_storage).await else { panic!("a set-up storage is ready") };
    introduce(&[&ada, &bo, &cy]);
    let mut caught_up = Vec::new();
    while caught_up.len() < 3 {
        caught_up.push(bo_heard.group_line(&group).await.1);
    }
    caught_up.sort();
    assert_eq!(caught_up, ["hi ada", "hi cy, bo is away", "the map"]);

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

async fn moment(heard: &mut Heard, wanted: impl Fn(&MomentInfo) -> bool) -> MomentInfo {
    heard
        .until(|e| match e {
            BurrowEvent::Moment { moment } if wanted(moment) => Some(moment.clone()),
            _ => None,
        })
        .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn moments_reach_their_audience_and_comments_show_between_mutual_friends() {
    let (_, ada, mut ada_heard) = person("Phone").await;
    let (_, bo, mut bo_heard) = person("Phone").await;
    let (_, cy, mut cy_heard) = person("Phone").await;
    let (_, dee, mut dee_heard) = person("Phone").await;
    introduce(&[&ada, &bo, &cy, &dee]);
    befriend(&ada, &bo, &mut ada_heard, &mut bo_heard).await;
    befriend(&cy, &bo, &mut cy_heard, &mut bo_heard).await;
    befriend(&dee, &bo, &mut dee_heard, &mut bo_heard).await;
    befriend(&dee, &ada, &mut dee_heard, &mut ada_heard).await;
    let (ada_id, bo_id, cy_id) = (ada.me().unwrap().person, bo.me().unwrap().person, cy.me().unwrap().person);

    let posted = bo.post_moment("sunrise on the ridge".into(), Vec::new(), MomentAudience::Friends { people: Vec::new() }).await.unwrap();
    for heard in [&mut ada_heard, &mut cy_heard, &mut dee_heard] {
        let seen = moment(heard, |m| m.moment == posted.moment).await;
        assert_eq!((seen.owner.as_str(), seen.text.as_str()), (bo_id.as_str(), "sunrise on the ridge"));
    }

    ada.comment_moment(posted.moment.clone(), "so early!".into()).await.unwrap();
    cy.like_moment(posted.moment.clone(), true).await.unwrap();
    let at_bo = moment(&mut bo_heard, |m| m.comments.len() == 1 && m.likes.len() == 1).await;
    assert_eq!((at_bo.comments[0].by.as_str(), at_bo.likes[0].as_str()), (ada_id.as_str(), cy_id.as_str()));
    let at_dee = moment(&mut dee_heard, |m| !m.comments.is_empty()).await;
    assert_eq!(at_dee.comments[0].text, "so early!");
    tokio::time::sleep(Duration::from_millis(500)).await;
    let at_cy = cy.moments(None, 10).await;
    assert!(at_cy[0].comments.is_empty(), "cy does not know ada, so her comment stays hidden");
    assert_eq!(at_cy[0].likes.as_slice(), std::slice::from_ref(&cy_id));
    assert!(ada.moments(None, 10).await[0].likes.is_empty(), "nor does ada see cy's like");

    let group = create(&bo, "Ridge runners", vec![ada_id.clone(), cy_id.clone()]).await;
    joined(&mut ada_heard).await;
    joined(&mut cy_heard).await;
    let in_group = bo.post_moment("route for sunday".into(), Vec::new(), MomentAudience::Group { group: group.clone() }).await.unwrap();
    moment(&mut cy_heard, |m| m.moment == in_group.moment).await;
    cy.comment_moment(in_group.moment.clone(), "count me in".into()).await.unwrap();
    let at_ada = moment(&mut ada_heard, |m| m.moment == in_group.moment && !m.comments.is_empty()).await;
    assert_eq!((at_ada.comments[0].by.as_str(), at_ada.group.as_deref()), (cy_id.as_str(), Some(group.as_str())));

    bo.delete_moment(posted.moment.clone()).await.unwrap();
    dee_heard.until(|e| matches!(e, BurrowEvent::MomentDeleted { moment } if moment == &posted.moment).then_some(())).await;
    assert!(dee.moments(None, 10).await.iter().all(|m| m.moment != posted.moment));
    for app in [ada, bo, cy, dee] {
        app.close().await.unwrap();
    }
}

struct Link {
    code: Option<mpsc::UnboundedSender<String>>,
}

#[async_trait::async_trait]
impl app::BurrowLinkUi for Link {
    fn show_code(&self, _code: String, link: String) {
        let _ = self.code.as_ref().expect("only the new device shows a code").send(link);
    }

    async fn confirm_words(&self, _words: Vec<String>) -> bool {
        true
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_device_linked_after_the_group_exists_joins_it() {
    let (_, ada, mut ada_heard) = person("Phone").await;
    let (_, bo, mut bo_heard) = person("Phone").await;
    introduce(&[&ada, &bo]);
    befriend(&ada, &bo, &mut ada_heard, &mut bo_heard).await;
    let group = create(&bo, "Book club", vec![ada.me().unwrap().person]).await;
    assert_eq!(joined(&mut ada_heard).await, group);

    let laptop_storage = Arc::new(MemoryStorage::default());
    let (Opening::NeedsSetup(setup), mut laptop_heard) = open(&laptop_storage).await else { panic!("a fresh storage needs setup") };
    let (code, mut shown) = mpsc::unbounded_channel();
    let joining = tokio::spawn(async move { setup.link_this_device(Arc::new(Link { code: Some(code) })).await });
    let link = shown.recv().await.unwrap();
    ada.add_device(&link, "Laptop".into(), None, false, Arc::new(Link { code: None })).await.unwrap();
    let laptop = joining.await.unwrap().unwrap();
    introduce(&[&ada, &bo, &laptop]);
    assert_eq!(joined(&mut laptop_heard).await, group);
    bo.send_to_group(&group, "chapter two tonight".into(), None, Vec::new()).await.unwrap();
    assert_eq!(laptop_heard.group_line(&group).await.1, "chapter two tonight");
    laptop.send_to_group(&group, "from the laptop".into(), None, Vec::new()).await.unwrap();
    assert_eq!(bo_heard.group_line(&group).await.1, "from the laptop");
    for app in [ada, bo, laptop] {
        app.close().await.unwrap();
    }
}

async fn link(keeper: &Arc<App>, label: &str) -> (Arc<App>, Heard) {
    let storage = Arc::new(MemoryStorage::default());
    let (Opening::NeedsSetup(setup), heard) = open(&storage).await else { panic!("a fresh storage needs setup") };
    let (code, mut shown) = mpsc::unbounded_channel();
    let joining = tokio::spawn(async move { setup.link_this_device(Arc::new(Link { code: Some(code) })).await });
    let link = shown.recv().await.unwrap();
    keeper.add_device(&link, label.into(), None, false, Arc::new(Link { code: None })).await.unwrap();
    (joining.await.unwrap().unwrap(), heard)
}

async fn said(heard: &mut Heard, group: &str, text: &str) {
    while heard.group_line(group).await.1 != text {}
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_device_linked_while_the_keeper_is_away_joins_through_its_other_devices() {
    let (_, ada, mut ada_heard) = person("Phone").await;
    let (laptop, mut laptop_heard) = link(&ada, "Laptop").await;
    let (desk, mut desk_heard) = link(&ada, "Desk").await;
    let (_, bo, mut bo_heard) = person("Phone").await;
    introduce(&[&ada, &laptop, &desk, &bo]);
    befriend(&ada, &bo, &mut ada_heard, &mut bo_heard).await;
    let group = create(&bo, "Book club", vec![ada.me().unwrap().person]).await;
    assert_eq!(joined(&mut laptop_heard).await, group);
    assert_eq!(joined(&mut desk_heard).await, group);
    bo.send_to_group(&group, "chapter one is done".into(), None, Vec::new()).await.unwrap();
    said(&mut laptop_heard, &group, "chapter one is done").await;

    let (tablet, mut tablet_heard) = link(&ada, "Tablet").await;
    ada.close().await.unwrap();
    introduce(&[&laptop, &desk, &bo, &tablet]);
    assert_eq!(joined(&mut tablet_heard).await, group);
    let history = format!("group-{group}");
    timeout(Duration::from_secs(20), async {
        while !tablet.messages(&history, None, 10).await.unwrap().iter().any(|entry| entry.text == "chapter one is done") {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("the tablet holds what was said before it was linked");
    bo.send_to_group(&group, "chapter two tonight".into(), None, Vec::new()).await.unwrap();
    said(&mut tablet_heard, &group, "chapter two tonight").await;
    tablet.send_to_group(&group, "from the tablet".into(), None, Vec::new()).await.unwrap();
    said(&mut bo_heard, &group, "from the tablet").await;
    said(&mut desk_heard, &group, "chapter one is done").await;
    said(&mut desk_heard, &group, "chapter two tonight").await;
    said(&mut desk_heard, &group, "from the tablet").await;
    for app in [laptop, desk, bo, tablet] {
        app.close().await.unwrap();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_member_who_is_not_a_friend_is_reached_once_its_address_is_known() {
    let (_, ada, mut ada_heard) = person("Phone").await;
    let (_, bo, mut bo_heard) = person("Phone").await;
    let (cy_storage, cy, mut cy_heard) = person("Phone").await;
    introduce(&[&ada, &bo, &cy]);
    befriend(&ada, &bo, &mut ada_heard, &mut bo_heard).await;
    befriend(&cy, &bo, &mut cy_heard, &mut bo_heard).await;
    let group = create(&bo, "Night walks", vec![ada.me().unwrap().person, cy.me().unwrap().person]).await;
    assert_eq!(joined(&mut ada_heard).await, group);
    assert_eq!(joined(&mut cy_heard).await, group);
    bo.close().await.unwrap();
    cy.close().await.unwrap();
    ada.send_to_group(&group, "while you were both away".into(), None, Vec::new()).await.unwrap();
    let (Opening::Ready(cy), mut cy_heard) = open(&cy_storage).await else { panic!("a set-up storage is ready") };
    introduce(&[&ada, &cy]);
    assert_eq!(cy_heard.group_line(&group).await.1, "while you were both away");
    for app in [ada, cy] {
        app.close().await.unwrap();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn group_messages_are_edited_and_deleted_by_their_author_also_for_a_member_who_was_away() {
    let (_, ada, mut ada_heard) = person("Phone").await;
    let (bo_storage, bo, mut bo_heard) = person("Phone").await;
    introduce(&[&ada, &bo]);
    befriend(&ada, &bo, &mut ada_heard, &mut bo_heard).await;
    let group = create(&ada, "Book club", vec![bo.me().unwrap().person]).await;
    assert_eq!(joined(&mut bo_heard).await, group);
    let conversation = format!("group-{group}");
    let typo = ada.send_to_group(&group, "chapter 3 by fridya".into(), None, Vec::new()).await.unwrap();
    let oops = ada.send_to_group(&group, "not for this group".into(), None, Vec::new()).await.unwrap();
    assert_eq!(bo_heard.group_line(&group).await.1, "chapter 3 by fridya");
    assert_eq!(bo_heard.group_line(&group).await.1, "not for this group");
    assert!(bo.delete_for_everyone(&conversation, &oops.id).await.is_err(), "only the author");

    bo.close().await.unwrap();
    drop(bo);
    ada.edit_message(&conversation, &typo.id, "chapter 3 by friday".into()).await.unwrap();
    ada.delete_for_everyone(&conversation, &oops.id).await.unwrap();
    let (Opening::Ready(bo), mut bo_heard) = open(&bo_storage).await else { panic!("a set-up storage is ready") };
    introduce(&[&ada, &bo]);
    let edited = bo_heard
        .until(|e| match e {
            BurrowEvent::Edited { entry, .. } => Some(entry.clone()),
            _ => None,
        })
        .await;
    bo_heard.until(|e| matches!(e, BurrowEvent::Retracted { id, .. } if *id == oops.id).then_some(())).await;
    assert_eq!((edited.text.as_str(), edited.edited.is_some()), ("chapter 3 by friday", true));
    let shown: Vec<(String, bool)> =
        bo.messages(&conversation, None, 10).await.unwrap().into_iter().rev().map(|e| (e.text, e.retracted)).collect();
    assert_eq!(shown, [("chapter 3 by friday".to_string(), false), (String::new(), true)]);
    ada.close().await.unwrap();
    bo.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_group_message_shows_delivered_once_a_member_holds_it() {
    let (_, ada, mut ada_heard) = person("Phone").await;
    let (_, bo, mut bo_heard) = person("Phone").await;
    introduce(&[&ada, &bo]);
    befriend(&ada, &bo, &mut ada_heard, &mut bo_heard).await;
    let group = create(&ada, "Tea", vec![bo.me().unwrap().person]).await;
    assert_eq!(joined(&mut bo_heard).await, group);
    let conversation = format!("group-{group}");
    let sent = ada.send_to_group(&group, "kettle is on".into(), None, Vec::new()).await.unwrap();
    assert!(!sent.delivered);
    assert_eq!(bo_heard.group_line(&group).await.1, "kettle is on");
    ada_heard
        .until(|e| matches!(e, BurrowEvent::Delivered { person, ids } if *person == conversation && ids.contains(&sent.id)).then_some(()))
        .await;
    let shown = ada.messages(&conversation, None, 10).await.unwrap();
    assert!(shown.iter().any(|e| e.id == sent.id && e.delivered));
    ada.close().await.unwrap();
    bo.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_group_is_made_at_once_and_a_device_whose_keys_came_later_joins_and_reads_it() {
    let (_, ada, mut ada_heard) = person("Phone").await;
    let (_, bo, mut bo_heard) = person("Phone").await;
    let (laptop, mut laptop_heard) = link(&bo, "Laptop").await;
    introduce(&[&ada, &bo]);
    introduce(&[&bo, &laptop]);
    befriend(&ada, &bo, &mut ada_heard, &mut bo_heard).await;
    let group = ada.create_group("Cats".into(), vec![bo.me().unwrap().person]).await.expect("made without waiting for keys").group;
    ada.send_to_group(&group, "the first cat".into(), None, Vec::new()).await.unwrap();
    assert_eq!(joined(&mut laptop_heard).await, group);
    said(&mut laptop_heard, &group, "the first cat").await;
    laptop.send_to_group(&group, "from the laptop".into(), None, Vec::new()).await.unwrap();
    said(&mut ada_heard, &group, "from the laptop").await;
    for app in [ada, bo, laptop] {
        app.close().await.unwrap();
    }
}
