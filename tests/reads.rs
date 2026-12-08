use std::{sync::Arc, time::Duration};

use burrow::app::{App, BurrowEvent, Opening, Retention};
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

async fn read_by(app: &Arc<App>, conversation: &str, reader: &str) -> Option<u64> {
    let found = app.conversations().await.unwrap().into_iter().find(|c| c.person == conversation)?;
    found.read_by.into_iter().find(|r| r.person == reader).map(|r| r.up_to)
}

async fn unread(app: &Arc<App>, conversation: &str) -> u64 {
    app.conversations().await.unwrap().into_iter().find(|c| c.person == conversation).map_or(0, |c| c.unread)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn reading_on_one_device_clears_the_others_and_tells_the_sender_even_later() {
    let (_, phone, mut phone_heard) = person("Sakura").await;
    let (haru_storage, haru, mut haru_heard) = person("Haru").await;
    introduce(&[&phone, &haru]);
    befriend(&phone, &haru, &mut haru_heard, &mut phone_heard).await;
    let (_, laptop, mut laptop_heard) = second_device(&phone).await;
    introduce(&[&phone, &haru, &laptop]);
    let (sakura, haru_id) = (phone.me().unwrap().person, haru.me().unwrap().person);
    eventually("Haru knows the laptop", async || haru.friends()[0].devices.len() == 2).await;
    tokio::time::sleep(Duration::from_secs(2)).await;
    haru.send(&sakura, "lunch?".into(), None, Vec::new()).await.unwrap();
    let second = haru.send(&sakura, "at noon".into(), None, Vec::new()).await.unwrap();
    eventually("both devices have both", async || unread(&phone, &haru_id).await == 2 && unread(&laptop, &haru_id).await == 2).await;

    let seq = phone.messages(&haru_id, None, 1).await.unwrap()[0].seq;
    phone.mark_read(&haru_id, seq).await;
    assert_eq!(unread(&phone, &haru_id).await, 0);
    laptop_heard.until(|e| matches!(e, BurrowEvent::Read { reader, .. } if *reader == sakura).then_some(())).await;
    assert_eq!(unread(&laptop, &haru_id).await, 0, "read on the phone, read on the laptop");
    let up_to = haru_heard.until(|e| match e {
        BurrowEvent::Read { person, reader, up_to } if *person == sakura && *reader == sakura => Some(*up_to),
        _ => None,
    });
    assert_eq!(up_to.await, second.seq, "the sender sees up to which message");
    assert_eq!(read_by(&haru, &sakura, &sakura).await, Some(second.seq));

    haru.close().await.unwrap();
    drop(haru);
    let laptop_sent = laptop.send(&haru_id, "on my way".into(), None, Vec::new()).await.unwrap();
    let (Opening::Ready(haru), _) = open(&haru_storage, Retention::default()).await else { panic!() };
    introduce(&[&phone, &haru, &laptop]);
    haru.catch_up().await;
    eventually("the message reached Haru", async || haru.messages(&sakura, None, 5).await.unwrap().iter().any(|e| e.id == laptop_sent.id))
        .await;
    let seq = haru.messages(&sakura, None, 1).await.unwrap()[0].seq;
    haru.mark_read(&sakura, seq).await;
    let seen_up_to = laptop_sent.seq;
    eventually("Haru's receipt reached both of Sakura's devices", async || {
        read_by(&phone, &haru_id, &haru_id).await.is_some() && read_by(&laptop, &haru_id, &haru_id).await == Some(seen_up_to)
    })
    .await;

    haru.set_read_receipts(false).await.unwrap();
    let ignored = phone.send(&haru_id, "did you see?".into(), None, Vec::new()).await.unwrap();
    eventually("it arrived", async || haru.messages(&sakura, None, 5).await.unwrap().iter().any(|e| e.id == ignored.id)).await;
    let seq = haru.messages(&sakura, None, 1).await.unwrap()[0].seq;
    haru.mark_read(&sakura, seq).await;
    let busy = haru.send(&sakura, "busy now".into(), None, Vec::new()).await.unwrap();
    eventually("Haru's reply arrived", async || phone.messages(&haru_id, None, 5).await.unwrap().iter().any(|e| e.id == busy.id)).await;
    let last = phone.messages(&haru_id, None, 1).await.unwrap()[0].seq;
    phone.mark_read(&haru_id, last).await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(
        read_by(&phone, &haru_id, &haru_id).await < Some(phone.messages(&haru_id, None, 1).await.unwrap()[0].seq),
        "receipts off sends none"
    );
    assert_eq!(read_by(&haru, &sakura, &sakura).await, Some(second.seq), "and sees none");
    phone.close().await.unwrap();
    laptop.close().await.unwrap();
    haru.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_group_shows_how_far_each_member_read() {
    let (_, ada, mut ada_heard) = person("Ada").await;
    let (_, bo, mut bo_heard) = person("Bo").await;
    let (_, cy, mut cy_heard) = person("Cy").await;
    introduce(&[&ada, &bo, &cy]);
    befriend(&ada, &bo, &mut bo_heard, &mut ada_heard).await;
    befriend(&ada, &cy, &mut cy_heard, &mut ada_heard).await;
    let (bo_id, cy_id) = (bo.me().unwrap().person, cy.me().unwrap().person);
    let group = timeout(Duration::from_secs(30), async {
        loop {
            if let Ok(info) = ada.create_group("Hikers".into(), vec![bo_id.clone(), cy_id.clone()]).await {
                return info.group;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap();
    let conversation = format!("group-{group}");
    let hello = ada.send_to_group(&group, "trail at 8".into(), None, Vec::new()).await.unwrap();
    for member in [&bo, &cy] {
        eventually("the member got it", async || member.messages(&conversation, None, 5).await.unwrap().iter().any(|e| e.id == hello.id))
            .await;
        let seq = member.messages(&conversation, None, 1).await.unwrap()[0].seq;
        member.mark_read(&conversation, seq).await;
    }
    eventually("both read marks reached the author", async || {
        read_by(&ada, &conversation, &bo_id).await == Some(hello.seq) && read_by(&ada, &conversation, &cy_id).await == Some(hello.seq)
    })
    .await;
    eventually("members see each other's too", async || read_by(&bo, &conversation, &cy_id).await.is_some()).await;
    for app in [ada, bo, cy] {
        app.close().await.unwrap();
    }
}
