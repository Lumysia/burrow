use std::{sync::Arc, time::Duration};

use burrow::app::{App, MemoryStorage, Opening, Retention};
use tokio::time::timeout;

mod common;

use common::*;

async fn reopen(storage: &Arc<MemoryStorage>) -> (Arc<App>, Heard) {
    let (Opening::Ready(app), heard) = open(storage, Retention::default()).await else { panic!("the device opens again") };
    (app, heard)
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

async fn has(app: &Arc<App>, person: &str, text: &str) -> bool {
    app.messages(person, None, 100).await.unwrap().iter().any(|e| e.text == text)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_message_left_on_another_own_device_is_handed_to_a_mutual_friend_who_comes_later() {
    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (_, laptop, _) = second_device(&phone).await;
    let (haru_storage, haru, mut haru_heard) = person("Haru").await;
    let (kai_storage, kai, mut kai_heard) = person("Kai").await;
    introduce(&[&phone, &laptop, &haru, &kai]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    befriend(&phone, &kai, &mut kai_heard, &mut phone_heard).await;
    befriend(&haru, &kai, &mut kai_heard, &mut haru_heard).await;
    eventually("the laptop knows both friends", async || laptop.friends().len() == 2).await;
    let (sakura, haru_id) = (phone.me().unwrap().person, haru.me().unwrap().person);
    for app in [haru, kai] {
        app.close().await.unwrap();
    }

    phone.send(&haru_id, "left with the laptop".into(), None, Vec::new()).await.unwrap();
    eventually("the laptop has its own copy", async || has(&laptop, &haru_id, "left with the laptop").await).await;
    phone.close().await.unwrap();
    drop(phone);

    let (kai, _) = reopen(&kai_storage).await;
    let before = kai.network().storage_used().await.unwrap();
    introduce(&[&laptop, &kai]);
    kai.catch_up().await;
    eventually("kai took what the laptop handed it", async || kai.network().storage_used().await.unwrap() > before).await;
    laptop.close().await.unwrap();
    drop(laptop);

    let (haru, _) = reopen(&haru_storage).await;
    introduce(&[&haru, &kai]);
    haru.catch_up().await;
    eventually("haru got it from kai", async || has(&haru, &sakura, "left with the laptop").await).await;
    haru.close().await.unwrap();
    kai.close().await.unwrap();
}
