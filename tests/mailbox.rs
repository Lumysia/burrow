use std::{sync::Arc, time::Duration};

use burrow::{Circle, Device, DeviceEntry, Identity, MailboxLimits, Message, Node, PersonId, Relays, Saved, Settings};
use iroh_relay::server::{RelayConfig, RelayUrls, Server, ServerConfig};
use tokio::time::timeout;

async fn relay() -> (Server, String) {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/", listener.local_addr().unwrap());
    let mut relay = RelayConfig::from_http_listener(listener).unwrap();
    relay.relay_urls = Some(RelayUrls::new([url.parse().unwrap()]).unwrap());
    let mut config = ServerConfig::default();
    config.relay = Some(relay);
    (Server::spawn(config).await.unwrap(), url)
}

fn settings(relay: &str) -> Settings {
    Settings {
        relays: Relays::Own(vec![relay.into()]),
        dht: false,
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        ..Settings::default()
    }
}

struct Person {
    id: PersonId,
    device: Device,
    node: Arc<Node>,
}

async fn person(relay: &str) -> Person {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::default()), &settings(relay)).await.unwrap();
    Person { id: identity.id(), device, node }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_friend_who_is_never_online_with_you_gets_your_message_from_their_mailbox() {
    let (_relay, url) = relay().await;
    let (keeper, sakura, haru) = (person(&url).await, person(&url).await, person(&url).await);
    let link = keeper.node.volunteer_mailbox(MailboxLimits::default()).await.unwrap();
    sakura.node.learn(haru.node.addr());
    haru.node.learn(sakura.node.addr());
    sakura.node.request(&haru.node.invite().unwrap(), "Sakura".into()).await.unwrap();
    haru.node.next_message().await.unwrap();
    haru.node.accept(sakura.id, "Haru".into()).await.unwrap();
    sakura.node.next_message().await.unwrap();

    haru.node.add_mailbox(&link).await.unwrap();
    assert_eq!(haru.node.mailboxes().len(), 1);
    tokio::time::sleep(Duration::from_secs(1)).await;
    let (saved, list) = (haru.node.circle(), haru.node.own_list());
    haru.node.close().await;

    sakura.node.send_direct(haru.id, "left in your mailbox", None, Vec::new()).await.unwrap();
    tokio::time::sleep(Duration::from_secs(20)).await;
    sakura.node.close().await;

    let back = Node::start(&haru.device, Saved::new(list, saved), &settings(&url)).await.unwrap();
    back.catch_up().await;
    let text = timeout(Duration::from_secs(20), async {
        loop {
            if let Some((_, Message::Direct { text, .. })) = back.next_message().await {
                return text;
            }
        }
    })
    .await
    .expect("the message came from the mailbox");
    assert_eq!(text, "left in your mailbox");
    back.close().await;
    keeper.node.close().await;
}
