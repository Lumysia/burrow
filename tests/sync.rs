use std::{sync::Arc, time::Duration};

use burrow::app::{App, MemoryStorage, Opening, Retention};
use tokio::time::timeout;

mod common;

use common::*;

async fn reopen(storage: &Arc<MemoryStorage>) -> Arc<App> {
    let (Opening::Ready(app), _) = open(storage, Retention::default()).await else { panic!("the device opens again") };
    app
}

async fn eventually(what: &str, mut done: impl AsyncFnMut() -> bool) {
    timeout(Duration::from_secs(30), async {
        while !done().await {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("{what}"))
}

fn friend_name(app: &App) -> Option<String> {
    app.friends().first().and_then(|f| f.profile.as_ref()).map(|p| p.name.clone())
}

async fn rename(app: &Arc<App>, name: &str) {
    app.set_profile(name.into(), [("test.animal".to_string(), "owl".to_string())].into()).await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_friends_new_name_reaches_every_device_also_one_that_was_away() {
    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (laptop_storage, laptop, _) = second_device(&phone).await;
    let (haru_storage, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&phone, &laptop, &haru]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    eventually("the laptop knows Haru's name", async || friend_name(&laptop).as_deref() == Some("Haru")).await;

    laptop.close().await.unwrap();
    drop(laptop);
    rename(&haru, "Haru 2").await;
    eventually("the phone heard", async || friend_name(&phone).as_deref() == Some("Haru 2")).await;
    haru.close().await.unwrap();
    drop(haru);
    let laptop = reopen(&laptop_storage).await;
    introduce(&[&phone, &laptop]);
    laptop.catch_up().await;
    eventually("the laptop got it from the phone", async || friend_name(&laptop).as_deref() == Some("Haru 2")).await;

    laptop.close().await.unwrap();
    drop(laptop);
    let haru = reopen(&haru_storage).await;
    introduce(&[&phone, &haru]);
    haru.catch_up().await;
    rename(&haru, "Haru 3").await;
    eventually("the phone heard again", async || friend_name(&phone).as_deref() == Some("Haru 3")).await;
    phone.close().await.unwrap();
    drop(phone);
    let laptop = reopen(&laptop_storage).await;
    introduce(&[&laptop, &haru]);
    laptop.catch_up().await;
    haru.catch_up().await;
    eventually("Haru told the laptop itself", async || friend_name(&laptop).as_deref() == Some("Haru 3")).await;
    laptop.close().await.unwrap();
    haru.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn notes_on_friends_profile_fields_and_settings_are_the_same_on_every_device() {
    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (laptop_storage, laptop, _) = second_device(&phone).await;
    let (_, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&phone, &laptop, &haru]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    let haru_id = haru.me().unwrap().person;
    eventually("the laptop knows Haru", async || !laptop.friends().is_empty()).await;
    laptop.close().await.unwrap();
    drop(laptop);

    phone.set_friend_note(&haru_id, "test.nickname", Some("Bun".into())).unwrap();
    phone.set_friend_note(&haru_id, "test.favorite", Some("yes".into())).unwrap();
    phone.set_profile("Sakura".into(), [("test.color".to_string(), "coral".to_string())].into()).await.unwrap();
    phone.set_setting("visibility", Some("online".into())).unwrap();
    phone.set_read_receipts(false).await.unwrap();
    assert!(phone.set_setting("burrow.readReceipts", None).is_err());

    let laptop = reopen(&laptop_storage).await;
    introduce(&[&phone, &laptop]);
    laptop.catch_up().await;
    eventually("the laptop has the same marks and settings", async || {
        let friend = laptop.friends().into_iter().next().unwrap();
        friend.notes.get("test.nickname").map(String::as_str) == Some("Bun")
            && friend.notes.contains_key("test.favorite")
            && laptop.own_profile().and_then(|p| p.fields.get("test.color").cloned()).as_deref() == Some("coral")
            && laptop.setting("visibility").as_deref() == Some("online")
            && !laptop.read_receipts().await
    })
    .await;
    laptop.set_friend_note(&haru_id, "test.nickname", None).unwrap();
    eventually("and back", async || !phone.friends()[0].notes.contains_key("test.nickname")).await;
    eventually("haru sees the new field", async || {
        haru.profile_of(&phone.me().unwrap().person).is_some_and(|p| p.fields.get("test.color").map(String::as_str) == Some("coral"))
    })
    .await;
    laptop.close().await.unwrap();
    phone.close().await.unwrap();
    haru.close().await.unwrap();
}
