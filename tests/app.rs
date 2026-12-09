use std::{sync::Arc, time::Duration};

use burrow::app::{self, App, BurrowEvent, BurrowStorage, MemoryStorage, Opening, Retention};
use tokio::{sync::mpsc, time::timeout};

mod common;

use common::*;

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn friends_talk_and_see_each_others_profiles_through_the_app_layer() {
    let (_, checking, _) = person("Checking").await;
    assert_eq!(
        checking.me().unwrap().profile.unwrap().fields.get("test.animal").map(String::as_str),
        Some(" Otter"),
        "fields are kept as given"
    );
    assert!(
        checking.set_profile("Checking".into(), [("animal".to_string(), "wolf".to_string())].into()).await.is_err(),
        "keys name their app"
    );
    let many: std::collections::HashMap<String, String> = (0..33).map(|i| (format!("test.k{i}"), "v".to_string())).collect();
    assert!(checking.set_profile("Checking".into(), many).await.is_err(), "at most 32 fields");
    let (_, sakura, mut sakura_heard) = person("Phone").await;
    let (haru_storage, haru, mut haru_heard) = person("Tablet").await;
    introduce(&[&sakura, &haru]);
    befriend(&sakura, &haru, &mut haru_heard, &mut sakura_heard).await;
    let (sakura_id, haru_id) = (sakura.me().unwrap().person, haru.me().unwrap().person);

    let picture = vec![7u8; 1000];
    sakura.set_picture(Some(picture.clone())).await.unwrap();
    sakura.set_profile("Sakura".into(), [("test.color".to_string(), "coral".to_string())].into()).await.unwrap();
    let profile = haru_heard
        .until(|e| match e {
            BurrowEvent::Profile { person, profile }
                if person == &sakura_id
                    && profile.name == "Sakura"
                    && profile.picture.is_some()
                    && profile.fields.get("test.color").map(String::as_str) == Some("coral")
                    && haru.profile_of(person).is_some() =>
            {
                Some(profile.clone())
            }
            _ => None,
        })
        .await;
    assert_eq!((profile.name.as_str(), profile.fields.get("test.color").map(String::as_str)), ("Sakura", Some("coral")));
    let hash = profile.picture.clone().expect("a picture");
    timeout(Duration::from_secs(10), async {
        while haru.picture(&hash).await.unwrap().is_none() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the picture came without the app asking");
    assert_eq!(haru.picture(&hash).await.unwrap(), Some(picture));

    let sent = sakura.send(&haru_id, "hello".into(), None, Vec::new()).await.unwrap();
    assert!(sent.mine);
    let got = haru_heard
        .until(|e| match e {
            BurrowEvent::Message { person, entry, .. } if person == &sakura_id => Some(entry.clone()),
            _ => None,
        })
        .await;
    assert_eq!((got.text.as_str(), got.id.as_slice(), got.mine), ("hello", sent.id.as_slice(), false));
    let conversations = haru.conversations().await.unwrap();
    assert_eq!((conversations.len(), conversations[0].unread), (1, 1));
    haru.mark_read(&sakura_id, got.seq).await;
    assert_eq!(haru.conversations().await.unwrap()[0].unread, 0);
    assert_eq!(sakura.messages(&haru_id, None, 10).await.unwrap()[0].text, "hello");

    haru.close().await.unwrap();
    let (Opening::Ready(again), _) = open(&haru_storage, Retention::default()).await else { panic!("a set-up storage is ready") };
    let kept = again.messages(&sakura_id, None, 10).await.unwrap();
    assert_eq!(kept.iter().map(|e| e.text.as_str()).collect::<Vec<_>>(), ["hello"]);
    assert_eq!(again.conversations().await.unwrap()[0].unread, 0);
    assert_eq!(again.profile_of(&sakura_id).map(|p| p.name), Some("Sakura".into()));
    assert!(again.me().unwrap().keeper && again.me().unwrap().holds_root);
    again.close().await.unwrap();
    sakura.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_inbox_keeps_what_the_retention_allows_and_pages_newest_first() {
    let (_, sakura, mut sakura_heard) = person("Phone").await;
    let haru_storage = Arc::new(MemoryStorage::default());
    let keep = Retention { days: None, per_conversation: Some(70) };
    let (Opening::NeedsSetup(setup), mut haru_heard) = open(&haru_storage, keep).await else { panic!() };
    let (haru, _) = setup.create("Tablet".into(), true).await.unwrap();
    haru.set_profile("Tablet".into(), [("test.animal".to_string(), "panda".to_string())].into()).await.unwrap();
    introduce(&[&sakura, &haru]);
    befriend(&sakura, &haru, &mut haru_heard, &mut sakura_heard).await;
    let haru_id = haru.me().unwrap().person;
    let sakura_id = sakura.me().unwrap().person;
    for i in 0..100 {
        sakura.send(&haru_id, format!("note {i}"), None, Vec::new()).await.unwrap();
    }
    haru_heard.until(|e| matches!(e, BurrowEvent::Message { entry, .. } if entry.text == "note 99").then_some(())).await;
    let conversation = &haru.conversations().await.unwrap()[0];
    assert_eq!(conversation.count, 70);
    let newest = haru.messages(&sakura_id, None, 30).await.unwrap();
    assert_eq!(newest.first().unwrap().text, "note 99");
    let older = haru.messages(&sakura_id, Some(newest.last().unwrap().seq), 100).await.unwrap();
    assert_eq!(older.len(), 40);
    assert_eq!(older.last().unwrap().text, "note 30");
    let last = sakura.messages(&haru_id, None, 1).await.unwrap().remove(0);
    assert_eq!(last.text, "note 99");
    if !last.delivered {
        sakura_heard.until(|e| matches!(e, BurrowEvent::Delivered { ids, .. } if ids.contains(&last.id)).then_some(())).await;
    }
    assert!(sakura.messages(&haru_id, None, 1).await.unwrap()[0].delivered, "the sender sees its message arrived");
    haru.close().await.unwrap();
    sakura.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn linking_with_the_keeper_role_moves_the_root_and_saves_everything() {
    let (phone_storage, phone, _) = person("Phone").await;
    let laptop_storage = Arc::new(MemoryStorage::default());
    let (Opening::NeedsSetup(setup), _) = open(&laptop_storage, Retention::default()).await else { panic!() };
    let (code, mut shown) = mpsc::unbounded_channel();
    let (words, mut new_words) = mpsc::unbounded_channel();
    let joining = tokio::spawn(async move { setup.link_this_device(Arc::new(Link { code: Some(code), words })).await });
    let link = shown.recv().await.unwrap();
    let (words, mut keeper_words) = mpsc::unbounded_channel();
    phone.add_device(&link, "Laptop".into(), None, true, Arc::new(Link { code: None, words })).await.unwrap();
    let laptop = joining.await.unwrap().unwrap();
    assert_eq!(new_words.recv().await, keeper_words.recv().await);

    let me = laptop.me().unwrap();
    assert!(me.keeper && me.holds_root);
    assert_eq!(me.person, phone.me().unwrap().person);
    assert!(!phone.me().unwrap().holds_root);
    assert!(laptop_storage.get("v1/root".into()).unwrap().is_some());
    assert_eq!(laptop_storage.kind("v1/root"), Some(burrow::app::StorageKind::Secret));
    assert!(phone_storage.get("v1/root".into()).unwrap().is_none());
    let saved = app::stored_state(laptop_storage.as_ref()).unwrap().unwrap();
    assert_eq!(saved.list.unwrap().keeper().map(|k| k.to_z32()), Some(me.device));
    laptop.close().await.unwrap();
    phone.close().await.unwrap();
}

#[tokio::test]
async fn a_state_without_its_device_key_is_never_started() {
    let (storage, app, _) = person("Phone").await;
    app.close().await.unwrap();
    storage.delete("v1/device".into()).unwrap();
    let (sender, _heard) = mpsc::unbounded_channel();
    let refused = app::open(storage.clone(), Arc::new(Collect(sender)), config(Retention::default())).await;
    assert!(refused.is_err());
    assert!(storage.get("v1/device".into()).unwrap().is_none());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_profile_set_on_one_device_shows_on_the_others() {
    let (_, phone, mut phone_heard) = person("Phone").await;
    let laptop_storage = Arc::new(MemoryStorage::default());
    let (Opening::NeedsSetup(setup), _) = open(&laptop_storage, Retention::default()).await else { panic!() };
    let (code, mut shown) = mpsc::unbounded_channel();
    let (words, _new_words) = mpsc::unbounded_channel();
    let joining = tokio::spawn(async move { setup.link_this_device(Arc::new(Link { code: Some(code), words })).await });
    let link = shown.recv().await.unwrap();
    let (words, _keeper_words) = mpsc::unbounded_channel();
    phone.add_device(&link, "Laptop".into(), Some("#7FB3FF".into()), false, Arc::new(Link { code: None, words })).await.unwrap();
    let laptop = joining.await.unwrap().unwrap();
    introduce(&[&phone, &laptop]);

    let picture = vec![3u8; 2000];
    laptop.set_profile("Sakura".into(), Default::default()).await.unwrap();
    laptop.set_picture(Some(picture.clone())).await.unwrap();
    let me = phone.me().unwrap().person;
    let profile = phone_heard
        .until(|e| match e {
            BurrowEvent::Profile { person, profile } if person == &me && profile.name == "Sakura" && profile.picture.is_some() => {
                Some(profile.clone())
            }
            _ => None,
        })
        .await;
    assert_eq!(profile.name, "Sakura");
    let hash = profile.picture.clone().expect("a picture");
    assert_eq!(phone.picture(&hash).await.unwrap(), Some(picture));
    assert_eq!(phone.me().unwrap().profile.map(|p| p.name), Some("Sakura".into()));

    let hosting = burrow::Presence::Active { activity: b"kart night".to_vec(), room: Some("a-room".into()) };
    laptop.set_presence(hosting.clone(), Some(burrow::Presence::Online)).unwrap();
    let laptop_id = laptop.network().id().to_z32();
    phone_heard
        .until(|e| {
            matches!(e, BurrowEvent::Presence { person, device, presence } if person == &me && device == &laptop_id && *presence == hosting)
                .then_some(())
        })
        .await;
    let seen = phone.devices().into_iter().find(|d| d.device == laptop_id).unwrap();
    assert_eq!(seen.presence, hosting, "this person's other device shows what the laptop is doing");
    assert_eq!(laptop.devices().into_iter().find(|d| d.this).unwrap().presence, hosting);
    assert!(seen.last_seen > 0, "a connected device is seen now");

    let phone_id = phone.network().id().to_z32();
    laptop.rename_device(&laptop_id, "Study laptop".into()).unwrap();
    laptop.rename_device(&phone_id, "Pocket".into()).unwrap();
    let label = |app: &Arc<App>, device: &str| app.devices().into_iter().find(|d| d.device == device).unwrap().label;
    assert_eq!(
        (label(&laptop, &laptop_id), label(&laptop, &phone_id)),
        ("Study laptop".into(), "Pocket".into()),
        "a device that is not the keeper renames at once"
    );
    timeout(Duration::from_secs(20), async {
        while label(&phone, &laptop_id) != "Study laptop" || label(&phone, &phone_id) != "Pocket" {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("the keeper took both names");
    let color = |app: &Arc<App>, device: &str| app.devices().into_iter().find(|d| d.device == device).unwrap().color;
    assert_eq!(color(&phone, &laptop_id), Some("#7FB3FF".into()), "the color given when linking");
    laptop.set_device_color(&phone_id, Some("coral".into())).unwrap();
    timeout(Duration::from_secs(20), async {
        while color(&phone, &phone_id).as_deref() != Some("coral") || color(&laptop, &laptop_id).as_deref() != Some("#7FB3FF") {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("colors reach both devices");
    assert!(laptop.set_device_color(&phone_id, Some("x".repeat(33))).is_err());
    laptop.set_device_color(&phone_id, None).unwrap();
    assert_eq!(color(&laptop, &phone_id), None);
    assert!(laptop.rename_device(&laptop_id, "x".repeat(65)).is_err());
    laptop.close().await.unwrap();
    let gone = timeout(Duration::from_secs(20), async {
        loop {
            let laptop = phone.devices().into_iter().find(|d| d.device == laptop_id).unwrap();
            if laptop.presence == burrow::Presence::Offline {
                return laptop;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("the phone noticed the laptop left");
    assert!(gone.last_seen >= seen.last_seen, "when the laptop was last connected stays known after it left");
    phone.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_single_use_invite_lets_one_person_ask_and_a_block_keeps_them_out() {
    let (_, haru, mut haru_heard) = person("Tablet").await;
    let (_, sakura, _) = person("Phone").await;
    let (_, carol, _) = person("Laptop").await;
    introduce(&[&haru, &sakura, &carol]);
    let once = haru.new_invite(Some(1), Some(1)).await.unwrap();
    sakura.request(&once.link).await.unwrap();
    let sakura_id = sakura.me().unwrap().person;
    haru_heard.until(|e| matches!(e, BurrowEvent::Request { person, .. } if person == &sakura_id).then_some(())).await;
    assert_eq!(haru.invites().iter().find(|i| i.id == once.id).map(|i| i.used), None, "a used-up invite is not listed as open");
    let spent = carol.request(&once.link).await.unwrap_err().to_string();
    assert_eq!(spent, "this invite is used up, expired or revoked; ask for a new one", "the invite was for one person");

    haru.block(&sakura_id).await.unwrap();
    assert!(haru.requests().is_empty(), "blocking closes their open request");
    assert!(haru.marks().iter().any(|m| m.person == sakura_id && m.blocked));
    let open = haru.invite().unwrap();
    assert!(sakura.request(&open).await.is_err(), "a blocked person's device is refused");
    assert!(haru.requests().is_empty());

    let carol_id = carol.me().unwrap().person;
    carol.request(&open).await.unwrap();
    haru_heard.until(|e| matches!(e, BurrowEvent::Request { person, .. } if person == &carol_id).then_some(())).await;
    for app in [haru, sakura, carol] {
        app.close().await.unwrap();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn presence_sent_requests_and_forgetting_this_device() {
    let (_, sakura, mut sakura_heard) = person("Sakura").await;
    let (haru_storage, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&sakura, &haru]);
    let haru_id = haru.me().unwrap().person;
    sakura.request(&haru.invite().unwrap()).await.unwrap();
    assert_eq!(sakura.sent_requests().iter().map(|r| r.person.clone()).collect::<Vec<_>>(), std::slice::from_ref(&haru_id));
    let asking = haru_heard
        .until(|e| matches!(e, BurrowEvent::Request { person, .. } if !person.is_empty()).then(|| sakura.me().unwrap().person))
        .await;
    haru.accept(&asking).await.unwrap();
    sakura_heard.until(|e| matches!(e, BurrowEvent::Accepted { .. }).then_some(())).await;
    assert!(sakura.sent_requests().is_empty(), "an answered request is no longer waiting");

    assert_eq!(haru.friends()[0].presence, burrow::Presence::Online, "a connected friend who said nothing is online");
    let active = burrow::Presence::Active { activity: b"kart night".to_vec(), room: Some("a-room".into()) };
    sakura.set_presence(active.clone(), Some(burrow::Presence::Online)).unwrap();
    haru_heard.until(|e| matches!(e, BurrowEvent::Presence { presence: burrow::Presence::Online, .. }).then_some(())).await;
    assert_eq!(haru.friends()[0].presence, burrow::Presence::Online, "friends get what was chosen for them, not the room");
    assert!(haru.friends()[0].last_seen > 0, "a connected friend is seen now");
    assert_eq!(sakura.devices().into_iter().find(|d| d.this).unwrap().presence, active);

    haru.forget_this_device().await.unwrap();
    assert!(haru_storage.get("v1/state".into()).unwrap().is_none(), "nothing of this person is left on the device");
    assert!(haru_storage.get("v1/device".into()).unwrap().is_none());
    drop(sakura);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn profiles_open_and_close_one_after_another_in_one_process() {
    let (a_storage, a, _) = person("Profile A").await;
    let a_person = a.me().unwrap().person;
    let a_addr = a.network().addr();
    let a_invite = a.invite().unwrap();
    a.close().await.unwrap();
    let a_node = Arc::downgrade(a.network());
    drop(a);
    timeout(Duration::from_secs(5), async {
        while a_node.upgrade().is_some() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("nothing keeps a closed profile's node alive");

    let (_, b, _) = person("Profile B").await;
    assert_ne!(b.me().unwrap().person, a_person);
    b.network().learn(a_addr);
    let reached = timeout(Duration::from_secs(20), b.request(&a_invite)).await;
    assert!(!matches!(reached, Ok(Ok(_))), "a closed profile answers nothing");
    b.close().await.unwrap();
    drop(b);

    let (Opening::Ready(again), _) = open(&a_storage, Retention::default()).await else { panic!("profile A opens again") };
    assert_eq!(again.me().unwrap().person, a_person);
    again.close().await.unwrap();
}
