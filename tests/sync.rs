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

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_newly_linked_device_shows_each_friends_current_profile() {
    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (_, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&phone, &haru]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    rename(&haru, "Haru 2").await;
    eventually("the phone heard the new name", async || friend_name(&phone).as_deref() == Some("Haru 2")).await;
    haru.close().await.unwrap();

    let (_, laptop, _) = second_device(&phone).await;
    introduce(&[&phone, &laptop]);
    laptop.catch_up().await;
    eventually("the laptop knows haru", async || !laptop.friends().is_empty()).await;
    eventually("and shows the current name, not the one haru asked with", async || friend_name(&laptop).as_deref() == Some("Haru 2")).await;
    laptop.close().await.unwrap();
    phone.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stale_saved_name_is_never_shown_over_the_current_profile() {
    use burrow::app::BurrowStorage;
    let (phone_storage, phone, mut phone_heard) = person("Sakura").await;
    let (_, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&phone, &haru]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    let haru_id = haru.me().unwrap().person;
    rename(&haru, "Haru 2").await;
    eventually("the phone heard the new name", async || friend_name(&phone).as_deref() == Some("Haru 2")).await;
    phone.close().await.unwrap();
    drop(phone);
    haru.close().await.unwrap();

    type Stored = (String, Option<Vec<u8>>, std::collections::BTreeMap<String, String>);
    let stale: std::collections::BTreeMap<String, Stored> = [(haru_id, ("Haru 1".to_string(), None, Default::default()))].into();
    let told: std::collections::BTreeMap<String, [u8; 32]> = Default::default();
    phone_storage.put("v1/profiles".into(), postcard::to_stdvec(&(stale, told)).unwrap(), burrow::app::StorageKind::State).unwrap();
    let phone = reopen(&phone_storage).await;
    assert_eq!(friend_name(&phone).as_deref(), Some("Haru 2"));
    phone.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_new_name_reaches_a_friend_through_a_common_friend_without_the_two_meeting() {
    let (sakura_storage, sakura, mut sakura_heard) = person("Sakura").await;
    let (_, haru, mut haru_heard) = person("Haru").await;
    let (_, kai, mut kai_heard) = person("Kai").await;
    introduce(&[&sakura, &haru, &kai]);
    befriend(&sakura, &haru, &mut haru_heard, &mut sakura_heard).await;
    befriend(&sakura, &kai, &mut kai_heard, &mut sakura_heard).await;
    befriend(&haru, &kai, &mut kai_heard, &mut haru_heard).await;
    let haru_id = haru.me().unwrap().person;
    let name_of = |app: &App| app.friends().into_iter().find(|f| f.person == haru_id).and_then(|f| f.profile).map(|p| p.name);
    eventually("sakura knows haru's name", async || name_of(&sakura).as_deref() == Some("Haru")).await;
    sakura.close().await.unwrap();
    drop(sakura);

    let before = kai.network().storage_used().await.unwrap();
    rename(&haru, "Haru 3").await;
    eventually("kai holds the new name for sakura", async || kai.network().storage_used().await.unwrap() > before).await;
    haru.close().await.unwrap();

    let sakura = reopen(&sakura_storage).await;
    introduce(&[&sakura, &kai]);
    sakura.catch_up().await;
    eventually("sakura got the new name from kai", async || name_of(&sakura).as_deref() == Some("Haru 3")).await;
    sakura.close().await.unwrap();
    kai.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_own_device_knows_when_another_was_last_seen_from_the_devices_that_saw_it() {
    let (_, phone, _) = person("Sakura").await;
    let (laptop_storage, laptop, _) = second_device(&phone).await;
    laptop.close().await.unwrap();
    drop(laptop);
    let (_, tablet, _) = second_device(&phone).await;
    let tablet_id = tablet.devices().into_iter().find(|d| d.this).unwrap().device;
    let seen_on = |app: &App| app.devices().into_iter().find(|d| d.device == tablet_id).map_or(0, |d| d.last_seen);
    eventually("the phone sees the tablet", async || seen_on(&phone) > 0).await;
    tablet.close().await.unwrap();
    let closed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();

    let laptop = reopen(&laptop_storage).await;
    introduce(&[&phone, &laptop]);
    laptop.catch_up().await;
    eventually("the laptop learned it from the phone", async || seen_on(&laptop) + 120 >= closed).await;
    for app in [phone, laptop] {
        app.close().await.unwrap();
    }
}
