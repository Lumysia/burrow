use std::{sync::Arc, time::Duration};

use burrow::app::{App, BurrowEvent, InboxEntry, MemoryStorage, Opening, Retention};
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

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_device_linked_later_gets_the_conversations_from_before() {
    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (_, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&phone, &haru]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    let (sakura, haru_id) = (phone.me().unwrap().person, haru.me().unwrap().person);
    let picture = phone.network().attach(vec![5; 3000], "cat.png".into(), "image/png".into()).await.unwrap();
    phone.send(&haru_id, "first, from Sakura".into(), None, vec![picture.clone()]).await.unwrap();
    eventually_has(&haru, &sakura, "the friend got the first", "first, from Sakura").await;
    tokio::time::sleep(Duration::from_millis(1100)).await;
    haru.send(&sakura, "second, from Haru".into(), None, Vec::new()).await.unwrap();
    eventually_has(&phone, &haru_id, "the phone got the second", "second, from Haru").await;

    let (_, laptop, mut laptop_heard) = second_device(&phone).await;
    let expected = laptop_heard
        .until(|event| match event {
            BurrowEvent::Syncing { conversations, messages, .. } if *conversations > 0 => Some((*conversations, *messages)),
            _ => None,
        })
        .await;
    assert_eq!(expected, (1, 2), "the new device learns how much is coming before it arrives");
    eventually_has(&laptop, &haru_id, "the new device got the older conversation", "second, from Haru").await;
    let history: Vec<(String, bool)> =
        laptop.messages(&haru_id, None, 10).await.unwrap().into_iter().rev().map(|e| (e.text, e.mine)).collect();
    assert_eq!(
        history,
        [("first, from Sakura".to_string(), true), ("second, from Haru".to_string(), false)],
        "in the order they were sent"
    );
    let first = laptop.messages(&haru_id, None, 10).await.unwrap().pop().unwrap();
    assert_eq!(first.attachments, vec![picture], "attachments come as references");
    assert_eq!(laptop.conversations().await.unwrap()[0].unread, 0, "history from another own device is not new");
    laptop.close().await.unwrap();
    phone.close().await.unwrap();
    haru.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_group_the_person_left_is_not_handed_to_a_device_linked_later() {
    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (_, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&phone, &haru]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    let (sakura, haru_id) = (phone.me().unwrap().person, haru.me().unwrap().person);
    let group = timeout(Duration::from_secs(30), async {
        loop {
            match haru.create_group("Book club".into(), vec![sakura.clone()]).await {
                Ok(info) => return info.group,
                Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
            }
        }
    })
    .await
    .expect("friends shared their group keys");
    phone_heard.until(|event| matches!(event, BurrowEvent::GroupJoined { group: g } if *g == group).then_some(())).await;
    haru.send_to_group(&group, "before she left".into(), None, Vec::new()).await.unwrap();
    let conversation = format!("group-{group}");
    eventually_has(&phone, &conversation, "the member got the group message", "before she left").await;
    phone.leave_group(&group).await.unwrap();
    haru.send(&sakura, "a direct one".into(), None, Vec::new()).await.unwrap();
    eventually_has(&phone, &haru_id, "the phone got the direct message", "a direct one").await;

    let (_, laptop, _) = second_device(&phone).await;
    eventually_has(&laptop, &haru_id, "the new device got the direct conversation", "a direct one").await;
    tokio::time::sleep(Duration::from_secs(2)).await;
    let listed: Vec<String> = laptop.conversations().await.unwrap().into_iter().map(|c| c.person).collect();
    assert!(!listed.contains(&conversation), "a group left before linking stays off the new device: {listed:?}");
    for app in [phone, haru, laptop] {
        app.close().await.unwrap();
    }
}
