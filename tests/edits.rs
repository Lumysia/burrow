use std::{sync::Arc, time::Duration};

use burrow::app::{App, BurrowEvent, InboxEntry, MemoryStorage, Opening, Retention};
use tokio::time::timeout;

mod common;

use common::*;

async fn eventually(what: &str, mut done: impl AsyncFnMut() -> bool) {
    timeout(Duration::from_secs(20), async {
        while !done().await {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("{what}"))
}

async fn find(app: &Arc<App>, conversation: &str, id: &[u8]) -> Option<InboxEntry> {
    app.messages(conversation, None, 100).await.unwrap().into_iter().find(|e| e.id == id)
}

async fn reopen(storage: &Arc<MemoryStorage>) -> (Arc<App>, Heard) {
    let (Opening::Ready(app), heard) = open(storage, Retention::default()).await else { panic!("a stored person opens ready") };
    (app, heard)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn edits_and_deletions_reach_a_friend_who_was_away_and_only_the_author_makes_them() {
    let (_, sakura, mut sakura_heard) = person("Sakura").await;
    let (haru_storage, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&sakura, &haru]);
    befriend(&sakura, &haru, &mut haru_heard, &mut sakura_heard).await;
    let (sakura_id, haru_id) = (sakura.me().unwrap().person, haru.me().unwrap().person);
    let typo = sakura.send(&haru_id, "see you at noom".into(), None, Vec::new()).await.unwrap();
    let oops = sakura.send(&haru_id, "wrong chat".into(), None, Vec::new()).await.unwrap();
    let theirs = haru.send(&sakura_id, "ok!".into(), None, Vec::new()).await.unwrap();
    eventually("the friend got both", async || find(&haru, &sakura_id, &oops.id).await.is_some()).await;
    eventually("the reply arrived", async || find(&sakura, &haru_id, &theirs.id).await.is_some()).await;

    assert!(sakura.delete_for_everyone(&haru_id, &theirs.id).await.is_err(), "only the author deletes for everyone");
    assert!(sakura.edit_message(&haru_id, &theirs.id, "changed".into()).await.is_err(), "only the author edits");
    haru.network().send_change(burrow::PersonId::from_text(&sakura_id).unwrap(), typo.id.clone().try_into().unwrap(), None).await.unwrap();
    let forged = haru.send(&sakura_id, "after the forgery".into(), None, Vec::new()).await.unwrap();
    eventually("the later message arrived", async || find(&sakura, &haru_id, &forged.id).await.is_some()).await;
    let kept = find(&sakura, &haru_id, &typo.id).await.unwrap();
    assert!(!kept.retracted && kept.text == "see you at noom", "a retraction signed by someone else is refused");

    haru.close().await.unwrap();
    drop(haru);
    let edited = sakura.edit_message(&haru_id, &typo.id, "see you at noon".into()).await.unwrap();
    assert_eq!((edited.text.as_str(), edited.edited.is_some()), ("see you at noon", true));
    sakura.delete_for_everyone(&haru_id, &oops.id).await.unwrap();
    let gone = find(&sakura, &haru_id, &oops.id).await.unwrap();
    assert!(gone.retracted && gone.text.is_empty(), "deleted here at once");

    let (haru, mut heard) = reopen(&haru_storage).await;
    introduce(&[&sakura, &haru]);
    haru.catch_up().await;
    heard.until(|e| matches!(e, BurrowEvent::Retracted { id, .. } if *id == oops.id).then_some(())).await;
    eventually("the edit arrived after coming back", async || {
        find(&haru, &sakura_id, &typo.id).await.is_some_and(|e| e.text == "see you at noon" && e.edited.is_some())
    })
    .await;
    let deleted = find(&haru, &sakura_id, &oops.id).await.unwrap();
    assert!(deleted.retracted && deleted.text.is_empty(), "the friend shows it as deleted");
    sakura.close().await.unwrap();
    haru.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn deleting_for_me_and_clearing_reach_the_other_own_devices_and_stay_deleted() {
    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (_, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&phone, &haru]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    let haru_id = haru.me().unwrap().person;
    let (laptop_storage, laptop, _) = second_device(&phone).await;
    introduce(&[&phone, &haru, &laptop]);
    let first = phone.send(&haru_id, "keep this".into(), None, Vec::new()).await.unwrap();
    let second = phone.send(&haru_id, "drop this".into(), None, Vec::new()).await.unwrap();
    eventually("the laptop has both", async || find(&laptop, &haru_id, &second.id).await.is_some()).await;

    laptop.close().await.unwrap();
    drop(laptop);
    phone.delete_for_me(&haru_id, vec![second.id.clone()]).await.unwrap();
    assert!(find(&phone, &haru_id, &second.id).await.is_none());
    assert!(find(&haru, &phone.me().unwrap().person, &second.id).await.is_some(), "the friend keeps it");

    let (laptop, _) = reopen(&laptop_storage).await;
    introduce(&[&phone, &haru, &laptop]);
    laptop.catch_up().await;
    eventually("the laptop deleted it too", async || find(&laptop, &haru_id, &second.id).await.is_none()).await;
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(find(&phone, &haru_id, &second.id).await.is_none(), "history from the laptop does not bring it back");
    assert!(find(&laptop, &haru_id, &first.id).await.is_some());

    laptop.clear_conversation(&haru_id).await.unwrap();
    eventually("clearing reaches the phone", async || phone.messages(&haru_id, None, 10).await.unwrap().is_empty()).await;
    let after = haru.send(&phone.me().unwrap().person, "still friends".into(), None, Vec::new()).await.unwrap();
    eventually("new messages still come in", async || find(&phone, &haru_id, &after.id).await.is_some()).await;
    phone.close().await.unwrap();
    laptop.close().await.unwrap();
    haru.close().await.unwrap();
}
