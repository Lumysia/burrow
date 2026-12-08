use std::{sync::Arc, time::Duration};

use burrow::app::{App, InboxEntry, MemoryStorage, Opening, Retention};
use tokio::time::timeout;

mod common;

use common::*;

async fn reopen(storage: &Arc<MemoryStorage>) -> (Arc<App>, Heard) {
    let (Opening::Ready(app), heard) = open(storage, Retention::default()).await else { panic!("the device opens again") };
    (app, heard)
}

async fn eventually_has(app: &Arc<App>, person: &str, what: &str, text: &str) -> InboxEntry {
    timeout(Duration::from_secs(20), async {
        loop {
            let found = app.messages(person, None, 100).await.unwrap().into_iter().find(|e| e.text == text);
            if let Some(entry) = found {
                return entry;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("{what}"))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_message_sent_while_another_own_device_was_away_reaches_it_through_the_friend() {
    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (laptop_storage, laptop, _) = second_device(&phone).await;
    let (_, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&phone, &laptop, &haru]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    let haru_id = haru.me().unwrap().person;
    timeout(Duration::from_secs(20), async {
        while laptop.friends().is_empty() {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("the laptop knows the friend");
    laptop.close().await.unwrap();
    drop(laptop);

    phone.send(&haru_id, "sent from the phone".into(), None, Vec::new()).await.unwrap();
    let sakura = phone.me().unwrap().person;
    eventually_has(&haru, &sakura, "the friend got it", "sent from the phone").await;
    phone.close().await.unwrap();
    drop(phone);

    let (laptop, _) = reopen(&laptop_storage).await;
    introduce(&[&laptop, &haru]);
    let copy = eventually_has(&laptop, &haru_id, "the laptop got its person's own copy from the friend", "sent from the phone").await;
    assert!(copy.mine);
    laptop.close().await.unwrap();
    haru.close().await.unwrap();
}
