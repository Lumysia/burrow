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

async fn texts(app: &App, me: &str) -> Vec<(String, bool)> {
    app.messages(me, None, 100).await.unwrap().into_iter().map(|e| (e.text, e.mine)).collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn notes_to_myself_stay_mine_and_reach_my_other_devices_also_through_a_friend() {
    let (_, alone, _) = person("Mio").await;
    let mio = alone.me().unwrap().person;
    alone.send(&mio, "only here".into(), None, Vec::new()).await.unwrap();
    assert_eq!(texts(&alone, &mio).await, [("only here".to_string(), true)], "a device on its own keeps its notes");
    alone.close().await.unwrap();

    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (laptop_storage, laptop, _) = second_device(&phone).await;
    let (_, kai, mut kai_heard) = person("Kai").await;
    introduce(&[&phone, &laptop, &kai]);
    befriend(&phone, &kai, &mut kai_heard, &mut phone_heard).await;
    let me = phone.me().unwrap().person;
    eventually("the laptop knows kai", async || !laptop.friends().is_empty()).await;

    let note = phone.send(&me, "buy milk".into(), None, Vec::new()).await.unwrap();
    eventually("the laptop has the note", async || texts(&laptop, &me).await == [("buy milk".to_string(), true)]).await;
    phone.edit_message(&me, &note.id, "buy oat milk".into()).await.unwrap();
    eventually("and the edit", async || texts(&laptop, &me).await == [("buy oat milk".to_string(), true)]).await;
    assert!(phone.conversations().await.unwrap().iter().any(|c| c.person == me && c.unread == 0));
    assert!(kai.messages(&me, None, 10).await.unwrap().is_empty(), "nobody else reads them");

    laptop.close().await.unwrap();
    drop(laptop);
    phone.send(&me, "while the laptop was away".into(), None, Vec::new()).await.unwrap();
    tokio::time::sleep(Duration::from_secs(5)).await;
    phone.close().await.unwrap();
    drop(phone);

    let laptop = reopen(&laptop_storage).await;
    introduce(&[&laptop, &kai]);
    laptop.catch_up().await;
    eventually("kai carried the note to the laptop", async || {
        texts(&laptop, &me).await.iter().any(|(text, mine)| text == "while the laptop was away" && *mine)
    })
    .await;
    laptop.close().await.unwrap();
    kai.close().await.unwrap();
}
