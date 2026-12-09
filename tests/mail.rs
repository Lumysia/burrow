mod mail_server;

use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, MailSettings, MailState, Message, Node, PersonId, Relays, Saved, Settings};
use mail_server::TestMail;
use tokio::time::{sleep, timeout};

fn settings() -> Settings {
    Settings { relays: Relays::None, dht: false, nostr: Vec::new(), lan: false, mail_relays: Vec::new(), ..Settings::default() }
}

struct Person {
    id: PersonId,
    device: Device,
    address: String,
    node: Arc<Node>,
}

async fn person(name: &str) -> Person {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::default()), &settings()).await.unwrap();
    Person { id: identity.id(), device, address: format!("{name}@mail.test"), node }
}

async fn mail_on(node: &Arc<Node>, server: &TestMail, address: &str, on: bool) {
    let mut changes = node.mail_changes();
    node.start_mail(None);
    node.set_mail(MailSettings { on, relays: Vec::new(), account: Some(server.account(address)) }).await.unwrap();
    let wanted = if on { MailState::Ready } else { MailState::Off };
    timeout(Duration::from_secs(20), changes.wait_for(|status| status.state == wanted))
        .await
        .expect("the email path settles")
        .expect("the node is running");
}

async fn befriend(a: &Person, b: &Person) {
    a.node.learn(b.node.addr());
    b.node.learn(a.node.addr());
    a.node.request(&b.node.invite().unwrap(), "A".into()).await.unwrap();
    b.node.next_message().await.unwrap();
    b.node.accept(a.id, "B".into()).await.unwrap();
    a.node.next_message().await.unwrap();
}

async fn next_direct(node: &Node, within: Duration) -> Option<(Vec<u8>, String)> {
    timeout(within, async {
        loop {
            if let Some((_, Message::Direct { id, text, .. })) = node.next_message().await {
                return (id, text);
            }
        }
    })
    .await
    .ok()
}

async fn sent_while_away(server: &TestMail, haru_mail: bool) -> (Person, Saved) {
    let (sakura, haru) = (person("sakura").await, person("haru").await);
    mail_on(&sakura.node, server, &sakura.address, true).await;
    mail_on(&haru.node, server, &haru.address, haru_mail).await;
    befriend(&sakura, &haru).await;
    sleep(Duration::from_secs(2)).await;
    let saved = haru.node.saved();
    haru.node.close().await;

    sakura.node.send_direct(haru.id, "by email while you were away", None, Vec::new()).await.unwrap();
    timeout(Duration::from_secs(40), async {
        while haru_mail && server.mails(&haru.address).is_empty() {
            sleep(Duration::from_millis(200)).await;
        }
    })
    .await
    .expect("the mail reached the server");
    sleep(Duration::from_secs(if haru_mail { 1 } else { 15 })).await;
    sakura.node.close().await;
    (haru, saved)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_offline_friend_gets_the_message_by_email_once() {
    let server = TestMail::start().await;
    let (haru, saved) = sent_while_away(&server, true).await;
    let mails = server.mails(&haru.address);
    assert_eq!(mails.len(), 1, "one mail for the one message");
    assert!(!String::from_utf8_lossy(&mails[0]).contains("by email"), "the provider sees no text");
    server.deliver(&haru.address, mails[0].clone());
    server.deliver(&haru.address, b"From: <stranger@mail.test>\r\nSubject: hi\r\n\r\nhello\r\n".to_vec());

    let back = Node::start(&haru.device, saved, &settings()).await.unwrap();
    mail_on(&back, &server, &haru.address, true).await;
    let (_, text) = next_direct(&back, Duration::from_secs(20)).await.expect("the message came by email");
    assert_eq!(text, "by email while you were away");
    assert!(next_direct(&back, Duration::from_secs(3)).await.is_none(), "the second copy is not shown again");
    timeout(Duration::from_secs(10), async {
        while !server.mails(&haru.address).is_empty() {
            sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("every mail is deleted once fetched, a stranger's too");
    assert!(back.mail_status().received.is_some());
    back.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn with_email_off_nothing_goes_by_email() {
    let server = TestMail::start().await;
    let (haru, saved) = sent_while_away(&server, false).await;
    assert!(server.mails(&haru.address).is_empty(), "nobody mails a device that turned email off");

    let back = Node::start(&haru.device, saved, &settings()).await.unwrap();
    mail_on(&back, &server, &haru.address, true).await;
    assert!(next_direct(&back, Duration::from_secs(8)).await.is_none(), "no other path carries it here");
    back.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_away_own_device_gets_own_state_by_email() {
    let server = TestMail::start().await;
    let (me, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
    let entry = |device: &Device, label: &str| DeviceEntry { device: device.public(), label: label.into(), added: 0 };
    let list = me.list(vec![entry(&phone, "Phone"), entry(&laptop, "Laptop")]);
    let keeper = Node::start(&phone, Saved::new(Some(list.clone()), Circle::default()), &settings()).await.unwrap();
    let other = Node::start(&laptop, Saved::new(Some(list), Circle::default()), &settings()).await.unwrap();
    mail_on(&keeper, &server, "phone@mail.test", true).await;
    mail_on(&other, &server, "laptop@mail.test", true).await;
    keeper.learn(other.addr());
    other.learn(keeper.addr());
    sleep(Duration::from_secs(3)).await;
    let saved = other.saved();
    other.close().await;

    keeper.set_setting("app.theme", Some("dusk".into())).unwrap();
    timeout(Duration::from_secs(40), async {
        while server.mails("laptop@mail.test").is_empty() {
            sleep(Duration::from_millis(200)).await;
        }
    })
    .await
    .expect("own state went by email");
    keeper.close().await;

    let back = Node::start(&laptop, saved, &settings()).await.unwrap();
    mail_on(&back, &server, "laptop@mail.test", true).await;
    timeout(Duration::from_secs(20), async {
        while back.setting("app.theme").as_deref() != Some("dusk") {
            sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("the setting arrived by email");
    back.close().await;
}
