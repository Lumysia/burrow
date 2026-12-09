use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, Relays, Saved, Settings};
use tokio::time::timeout;

fn local() -> Settings {
    Settings {
        relays: Relays::None,
        proxy: Default::default(),
        direct_too: false,
        dht: false,
        bootstrap: Vec::new(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        data: None,
        storage: None,
        mail_relays: Vec::new(),
    }
}

fn entry(device: &Device, label: &str) -> DeviceEntry {
    DeviceEntry { device: device.public(), label: label.into(), added: 0 }
}

fn introduce(nodes: &[&Arc<Node>]) {
    for a in nodes {
        for b in nodes {
            if !Arc::ptr_eq(a, b) {
                a.learn(b.addr());
            }
        }
    }
}

async fn befriend(a: &Arc<Node>, b: &Arc<Node>, b_id: burrow::PersonId, a_id: burrow::PersonId) {
    a.request(&b.invite().unwrap(), "A".into()).await.unwrap();
    b.next_message().await.unwrap();
    b.accept(a_id, "B".into()).await.unwrap();
    a.next_message().await.unwrap();
    assert!(a.circle().friend(&b_id).is_some());
}

#[tokio::test]
async fn an_attachment_is_fetched_from_the_sender_and_opens() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;

    let photo: Vec<u8> = (0..200_000u32).map(|i| (i % 253) as u8).collect();
    let attachment = on_phone.attach(photo.clone(), "beach.jpg".into(), "image/jpeg".into()).await.unwrap();
    on_phone.send_direct(haru.id(), "look", None, vec![attachment.clone()]).await.unwrap();
    let got = timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Direct { attachments, .. })) = on_tablet.next_message().await {
                return attachments;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(got, vec![attachment.clone()]);
    let bytes = timeout(Duration::from_secs(20), on_tablet.fetch_attachment(sakura.id(), &got[0])).await.unwrap().unwrap();
    assert_eq!(bytes, photo);
    assert_eq!(on_tablet.fetch_attachment(sakura.id(), &got[0]).await.unwrap(), photo, "the second time it is local");

    let (stranger, laptop) = (Identity::generate(), Device::generate());
    let on_laptop =
        Node::start(&laptop, Saved::new(Some(stranger.list(vec![entry(&laptop, "Laptop")])), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_laptop]);
    assert!(on_laptop.fetch_attachment(sakura.id(), &attachment).await.is_err(), "a stranger is not a friend");
}

#[tokio::test]
async fn attachments_stay_in_the_data_folder_across_a_restart() {
    let folder = std::env::temp_dir().join(format!("burrow-test-{}", std::process::id()));
    let settings = Settings { data: Some(folder.clone()), ..local() };
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let list = sakura.list(vec![entry(&phone, "Phone")]);
    let node = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &settings).await.unwrap();
    let attachment = node.attach(b"kept".to_vec(), "note.txt".into(), "text/plain".into()).await.unwrap();
    let picture = std::env::temp_dir().join(format!("burrow-guess-{}", std::process::id()));
    std::fs::write(&picture, [0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, b'J', b'F', b'I', b'F', 0, 1]).unwrap();
    let guessed = node.attach_file(&picture, "x".into(), String::new(), None).await.unwrap();
    std::fs::remove_file(&picture).unwrap();
    assert_eq!(guessed.mime, "image/jpeg", "a file without a type is typed from its bytes");
    node.close().await;
    drop(node);
    tokio::time::sleep(Duration::from_millis(200)).await;
    let again = Node::start(&phone, Saved::new(Some(list), Circle::default()), &settings).await.unwrap();
    assert_eq!(again.fetch_attachment(sakura.id(), &attachment).await.unwrap(), b"kept");
    again.close().await;
    let _ = std::fs::remove_dir_all(folder);
}

fn folder(name: &str) -> std::path::PathBuf {
    let folder = std::env::temp_dir().join(format!("burrow-{name}-{}", std::process::id()));
    std::fs::create_dir_all(&folder).unwrap();
    folder
}

#[tokio::test]
async fn a_large_file_streams_both_ways_with_progress() {
    let place = folder("stream");
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;

    let source = place.join("video.bin");
    let bytes: Vec<u8> = (0..(5 * 1024 * 1024 + 123u32)).map(|i| (i % 249) as u8).collect();
    std::fs::write(&source, &bytes).unwrap();
    let sent = Arc::new(std::sync::Mutex::new(Vec::new()));
    let seen = sent.clone();
    let progress: burrow::Progress = Arc::new(move |done, total| seen.lock().unwrap().push((done, total)));
    let attachment = on_phone.attach_file(&source, "video.bin".into(), "video/mp4".into(), Some(progress)).await.unwrap();
    on_phone.send_direct(haru.id(), "video", None, vec![attachment.clone()]).await.unwrap();
    assert_eq!(attachment.size, bytes.len() as u64);
    let steps = sent.lock().unwrap().clone();
    assert!(steps.len() > 10 && steps.windows(2).all(|w| w[0].0 < w[1].0), "progress climbs");
    assert_eq!(steps.last().map(|(d, t)| d == t), Some(true));

    let target = place.join("got.bin");
    let fetched = Arc::new(std::sync::Mutex::new(0u64));
    let last = fetched.clone();
    let progress: burrow::Progress = Arc::new(move |done, _| *last.lock().unwrap() = done);
    timeout(Duration::from_secs(60), on_tablet.fetch_attachment_to(sakura.id(), &attachment, &target, Some(progress)))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(std::fs::read(&target).unwrap(), bytes);
    assert!(*fetched.lock().unwrap() >= bytes.len() as u64);
    let _ = std::fs::remove_dir_all(place);
}

#[tokio::test]
async fn the_storage_cap_lets_go_of_fetched_attachments_first() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    let mut sent = Vec::new();
    for n in 0..3u8 {
        sent.push(on_phone.attach(vec![n; 100_000], format!("{n}"), "x".into()).await.unwrap());
        on_phone.send_direct(haru.id(), "x", None, vec![sent[n as usize].clone()]).await.unwrap();
    }
    for attachment in &sent {
        on_tablet.fetch_attachment(sakura.id(), attachment).await.unwrap();
    }
    let own = on_tablet.attach(vec![9; 100_000], "mine".into(), "x".into()).await.unwrap();
    assert!(on_tablet.storage_used().await.unwrap() > 400_000);
    on_tablet.set_storage_cap(Some(250_000)).await.unwrap();
    assert!(on_tablet.storage_used().await.unwrap() <= 250_000, "kept within the cap");
    on_phone.close().await;
    assert_eq!(on_tablet.fetch_attachment(haru.id(), &own).await.unwrap(), vec![9; 100_000], "my own attachment stays");
    assert_eq!(on_tablet.fetch_attachment(sakura.id(), &sent[2]).await.unwrap(), vec![2; 100_000], "the newest fetched one stays");

    on_tablet.forget_attachment(&own).await.unwrap();
    assert!(on_tablet.storage_used().await.unwrap() < 150_000);
}

#[tokio::test]
async fn automatic_fetches_make_room_first_and_never_pass_the_cap() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    on_tablet.set_storage_cap(Some(250_000)).await.unwrap();
    let big = on_phone.attach(vec![7; 300_000], "big".into(), "x".into()).await.unwrap();
    on_phone.send_direct(haru.id(), "x", None, vec![big.clone()]).await.unwrap();
    assert!(on_tablet.prefetch_attachment(sakura.id(), &big).await.is_err(), "larger than the whole cap");
    assert_eq!(on_tablet.storage_used().await.unwrap(), 0, "and nothing of it stays");

    let mut sent = Vec::new();
    for n in 0..4u8 {
        sent.push(on_phone.attach(vec![n; 100_000], format!("{n}"), "x".into()).await.unwrap());
        on_phone.send_direct(haru.id(), "x", None, vec![sent[n as usize].clone()]).await.unwrap();
    }
    let mut fetching = tokio::task::JoinSet::new();
    for attachment in sent {
        let (node, from) = (on_tablet.clone(), sakura.id());
        fetching.spawn(async move { node.prefetch_attachment(from, &attachment).await });
    }
    let fetched = fetching.join_all().await;
    assert!(fetched.iter().filter(|f| f.is_ok()).count() >= 2, "{fetched:?}");
    assert!(on_tablet.storage_used().await.unwrap() <= 250_000, "never above the cap");
}

#[tokio::test]
async fn a_blob_larger_than_its_attachment_claims_is_refused_and_not_kept() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;

    let real = on_phone.attach(vec![3; 1_000_000], "big".into(), "x".into()).await.unwrap();
    on_phone.send_direct(haru.id(), "big", None, vec![real.clone()]).await.unwrap();
    let claimed = burrow::Attachment { size: 100_000, ..real.clone() };
    let before = on_tablet.storage_used().await.unwrap();
    assert!(on_tablet.fetch_attachment(sakura.id(), &claimed).await.is_err());
    assert!(on_tablet.prefetch_attachment(sakura.id(), &claimed).await.is_err());
    assert_eq!(on_tablet.storage_used().await.unwrap(), before, "nothing stays");
    assert_eq!(on_tablet.fetch_attachment(sakura.id(), &real).await.unwrap().len(), 1_000_000, "the honest record still works");
    let huge = burrow::Attachment { size: u64::MAX, ..real };
    assert!(on_tablet.fetch_attachment(sakura.id(), &huge).await.is_err());
}

#[tokio::test]
async fn a_friend_cannot_fetch_what_was_sent_to_someone_else() {
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let (kai, laptop) = (Identity::generate(), Device::generate());
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &local()).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &local()).await.unwrap();
    let on_laptop =
        Node::start(&laptop, Saved::new(Some(kai.list(vec![entry(&laptop, "Laptop")])), Circle::default()), &local()).await.unwrap();
    introduce(&[&on_phone, &on_tablet, &on_laptop]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;
    befriend(&on_phone, &on_laptop, kai.id(), sakura.id()).await;

    let note = on_phone.attach(vec![8; 50_000], "for haru".into(), "x".into()).await.unwrap();
    on_phone.send_direct(haru.id(), "just for you", None, vec![note.clone()]).await.unwrap();
    assert!(on_laptop.fetch_attachment(sakura.id(), &note).await.is_err(), "kai was not sent it");
    assert_eq!(on_tablet.fetch_attachment(sakura.id(), &note).await.unwrap(), vec![8; 50_000]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_fetch_cut_off_midway_continues_where_it_stopped() {
    let place = folder("resume");
    let (sakura, phone) = (Identity::generate(), Device::generate());
    let (haru, tablet) = (Identity::generate(), Device::generate());
    let at = |name: &str| Settings { data: Some(place.join(name)), ..local() };
    let from = sakura.id();
    let on_phone =
        Node::start(&phone, Saved::new(Some(sakura.list(vec![entry(&phone, "Phone")])), Circle::default()), &at("phone")).await.unwrap();
    let on_tablet =
        Node::start(&tablet, Saved::new(Some(haru.list(vec![entry(&tablet, "Tablet")])), Circle::default()), &at("tablet")).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    befriend(&on_phone, &on_tablet, haru.id(), sakura.id()).await;

    let bytes: Vec<u8> = (0..(48 * 1024 * 1024 + 7u32)).map(|i| (i.wrapping_mul(2654435761) >> 13) as u8).collect();
    let attachment = on_phone.attach(bytes.clone(), "film.bin".into(), String::new()).await.unwrap();
    on_phone.send_direct(haru.id(), "film", None, vec![attachment.clone()]).await.unwrap();
    let target = place.join("film.bin");

    let reports = Arc::new(std::sync::Mutex::new(Vec::<(u64, u64)>::new()));
    let (cut, mut cutting) = tokio::sync::mpsc::unbounded_channel();
    let seen = reports.clone();
    let progress: burrow::Progress = Arc::new(move |done, total| {
        seen.lock().unwrap().push((done, total));
        if done > total / 3 {
            let _ = cut.send(());
        }
    });
    let fetching = {
        let (on_tablet, attachment, target) = (on_tablet.clone(), attachment.clone(), target.clone());
        tokio::spawn(async move { on_tablet.fetch_attachment_to(from, &attachment, &target, Some(progress)).await })
    };
    cutting.recv().await.expect("a third arrived");
    let saved = on_phone.saved();
    on_phone.close().await;
    drop(on_phone);
    assert!(timeout(Duration::from_secs(30), fetching).await.unwrap().unwrap().is_err(), "the sender went away midway");
    let (stopped, total) = *reports.lock().unwrap().last().unwrap();
    assert!(stopped < total, "cut before the end: {stopped} of {total}");
    assert!(!target.exists());
    assert!(on_tablet.storage_used().await.unwrap() > 0, "what arrived stays held, so a sweep keeps it");

    let tablet_saved = on_tablet.saved();
    on_tablet.close().await;
    drop(on_tablet);
    tokio::time::sleep(Duration::from_millis(200)).await;
    let on_tablet = Node::start(&tablet, tablet_saved, &at("tablet")).await.unwrap();
    let on_phone = Node::start(&phone, saved, &at("phone")).await.unwrap();
    introduce(&[&on_phone, &on_tablet]);
    let again = Arc::new(std::sync::Mutex::new(Vec::<u64>::new()));
    let seen = again.clone();
    let progress: burrow::Progress = Arc::new(move |done, _| seen.lock().unwrap().push(done));
    timeout(Duration::from_secs(60), on_tablet.fetch_attachment_to(from, &attachment, &target, Some(progress))).await.unwrap().unwrap();
    assert_eq!(std::fs::read(&target).unwrap(), bytes, "the same bytes");
    let first = again.lock().unwrap()[0];
    assert!(first + 2 * 1024 * 1024 >= stopped, "after a restart too, progress picks up near {stopped}, not at 0: first report {first}");
    on_phone.close().await;
    on_tablet.close().await;
    let _ = std::fs::remove_dir_all(place);
}
