use burrow::app::BurrowEvent;

mod common;

use common::*;

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_message_held_by_a_common_friend_shows_as_held() {
    let (_, sakura, mut sakura_heard) = person("Sakura").await;
    let (_, haru, mut haru_heard) = person("Haru").await;
    let (_, kai, mut kai_heard) = person("Kai").await;
    introduce(&[&sakura, &haru, &kai]);
    befriend(&sakura, &haru, &mut haru_heard, &mut sakura_heard).await;
    befriend(&sakura, &kai, &mut kai_heard, &mut sakura_heard).await;
    befriend(&haru, &kai, &mut kai_heard, &mut haru_heard).await;
    let haru_id = haru.me().unwrap().person;
    haru.close().await.unwrap();

    let sent = sakura.send(&haru_id, "see you at six".into(), None, Vec::new()).await.unwrap();
    assert!(!sent.held && !sent.delivered);
    sakura_heard
        .until(|e| match e {
            BurrowEvent::Held { person, ids } if *person == haru_id && ids.contains(&sent.id) => Some(()),
            _ => None,
        })
        .await;
    let shown = sakura.messages(&haru_id, None, 10).await.unwrap();
    let entry = shown.iter().find(|e| e.id == sent.id).unwrap();
    assert!(entry.held && !entry.delivered, "the clock turns into held, not yet a tick");
    sakura.close().await.unwrap();
    kai.close().await.unwrap();
}
