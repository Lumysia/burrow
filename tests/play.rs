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

struct Person {
    identity: Identity,
    device: Device,
    node: Arc<Node>,
}

async fn person() -> Person {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::new()), &local()).await.unwrap();
    Person { identity, device, node }
}

async fn befriend(a: &Person, b: &Person) {
    a.node.learn(b.node.addr());
    b.node.learn(a.node.addr());
    a.node.request(&b.node.invite().unwrap(), "A".into()).await.unwrap();
    b.node.next_message().await.unwrap();
    b.node.accept(a.identity.id(), "B".into()).await.unwrap();
    a.node.next_message().await.unwrap();
}

async fn next_direct(node: &Node, within: Duration) -> Option<Vec<u8>> {
    loop {
        match timeout(within, node.next_message()).await {
            Ok(Some((_, Message::Direct { id, .. }))) => return Some(id),
            Ok(Some(_)) => {}
            _ => return None,
        }
    }
}

#[tokio::test]
async fn an_unconfirmed_message_reaches_the_app_once_per_run() {
    let (sakura, haru) = (person().await, person().await);
    befriend(&sakura, &haru).await;
    let first = haru.node.send_direct(sakura.identity.id(), "one", None, Vec::new()).await.unwrap();
    assert_eq!(next_direct(&sakura.node, Duration::from_secs(10)).await, Some(first.to_vec()));
    let second = haru.node.send_direct(sakura.identity.id(), "two", None, Vec::new()).await.unwrap();
    haru.node.catch_up().await;
    assert_eq!(next_direct(&sakura.node, Duration::from_secs(10)).await, Some(second.to_vec()), "not the first again");
    haru.node.catch_up().await;
    assert_eq!(next_direct(&sakura.node, Duration::from_secs(2)).await, None, "neither comes twice, though both are unconfirmed");
}

#[tokio::test]
async fn removing_a_friend_who_is_away_succeeds_and_tells_them_when_they_are_back() {
    let (sakura, haru) = (person().await, person().await);
    befriend(&sakura, &haru).await;
    let saved = haru.node.saved();
    haru.node.close().await;
    timeout(Duration::from_secs(60), sakura.node.remove(haru.identity.id())).await.unwrap().expect("removing succeeds while they are away");
    assert!(sakura.node.circle().friend(&haru.identity.id()).is_none());

    let back = Node::start(&haru.device, saved, &local()).await.unwrap();
    back.learn(sakura.node.addr());
    sakura.node.learn(back.addr());
    let mut told = false;
    for _ in 0..30 {
        back.catch_up().await;
        if back.circle().friend(&sakura.identity.id()).is_none() {
            told = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(told, "haru learned the friendship ended");
    let error = back.send_direct(sakura.identity.id(), "still friends?", None, Vec::new()).await;
    assert!(error.is_err(), "and does not send into the void");
}

#[tokio::test]
async fn a_request_survives_a_restart_and_a_declined_one_is_gone() {
    let (sakura, haru, kaito) = (person().await, person().await, person().await);
    sakura.node.learn(haru.node.addr());
    haru.node.learn(sakura.node.addr());
    sakura.node.learn(kaito.node.addr());
    kaito.node.learn(sakura.node.addr());
    haru.node.request(&sakura.node.invite().unwrap(), "Haru".into()).await.unwrap();
    kaito.node.request(&sakura.node.invite().unwrap(), "Kaito".into()).await.unwrap();
    for _ in 0..50 {
        if sakura.node.circle().requests().len() == 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let saved = sakura.node.saved();
    sakura.node.close().await;
    let back = Node::start(&sakura.device, saved, &local()).await.unwrap();
    let mut open = back.circle().requests();
    open.sort_by(|a, b| a.1.cmp(&b.1));
    assert_eq!(open.iter().map(|r| r.1.as_str()).collect::<Vec<_>>(), ["Haru", "Kaito"], "both requests came back");
    back.learn(haru.node.addr());
    back.learn(kaito.node.addr());
    back.decline(kaito.identity.id()).await.unwrap();
    assert_eq!(back.circle().requests().len(), 1, "the declined one left the list");
    let again = back.accept(kaito.identity.id(), "Sakura".into()).await.unwrap_err().to_string();
    assert_eq!(again, "no open request from them");
    back.accept(haru.identity.id(), "Sakura".into()).await.unwrap();
    assert!(back.circle().requests().is_empty());
    let accepted = timeout(Duration::from_secs(10), async {
        loop {
            if let Some((_, Message::Accept { .. })) = haru.node.next_message().await {
                return;
            }
        }
    })
    .await;
    assert!(accepted.is_ok(), "haru took the answer to a request made before the restart");
    let already = haru.node.request(&back.invite().unwrap(), "Haru".into()).await.unwrap_err().to_string();
    assert_eq!(already, "you are already friends");
}

#[tokio::test]
async fn a_message_to_someone_away_is_held_even_if_the_sender_leaves_soon_after() {
    let (sakura, haru, kaito) = (person().await, person().await, person().await);
    befriend(&sakura, &haru).await;
    befriend(&sakura, &kaito).await;
    befriend(&haru, &kaito).await;
    let saved = haru.node.saved();
    haru.node.close().await;
    let id = sakura.node.send_direct(haru.identity.id(), "while you were away", None, Vec::new()).await.unwrap();
    tokio::time::sleep(Duration::from_secs(5)).await;
    sakura.node.close().await;

    let back = Node::start(&haru.device, saved, &local()).await.unwrap();
    back.learn(kaito.node.addr());
    kaito.node.learn(back.addr());
    let mut got = None;
    for _ in 0..20 {
        back.catch_up().await;
        got = next_direct(&back, Duration::from_millis(500)).await;
        if got.is_some() {
            break;
        }
    }
    assert_eq!(got, Some(id.to_vec()), "kaito held it for haru");
}
