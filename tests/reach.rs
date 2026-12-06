use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, PersonId, Presence, Proxy, Relays, Saved, Settings};
use fast_socks5::server::{DnsResolveHelper, Socks5ServerProtocol, run_tcp_proxy};
use iroh_relay::server::{Access, AccessControl, ClientRequest, RelayConfig, RelayUrls, Server, ServerConfig};
use tokio::time::timeout;

const TOKEN: &str = "a-circle-secret";

#[derive(Debug)]
struct Token;

impl AccessControl for Token {
    async fn on_connect(&self, request: &ClientRequest) -> Access {
        match request.auth_token() {
            Some(token) if token == TOKEN => Access::Allow,
            _ => Access::Deny { reason: None },
        }
    }
}

async fn relay() -> (Server, String) {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let mut relay = RelayConfig::from_http_listener(listener).unwrap();
    relay.relay_urls = Some(RelayUrls::new([url.parse().unwrap()]).unwrap());
    relay.access = Arc::new(Token);
    let mut config = ServerConfig::default();
    config.relay = Some(relay);
    (Server::spawn(config).await.unwrap(), url)
}

async fn socks() -> (String, Arc<AtomicUsize>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("socks5h://{}", listener.local_addr().unwrap());
    let tunnels = Arc::new(AtomicUsize::new(0));
    let counted = tunnels.clone();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let counted = counted.clone();
            tokio::spawn(async move {
                let protocol = Socks5ServerProtocol::accept_no_auth(stream).await?;
                let (protocol, _, target) = protocol.read_command().await?.resolve_dns().await?;
                counted.fetch_add(1, Ordering::SeqCst);
                run_tcp_proxy(protocol, &target, Duration::from_secs(10), false).await?;
                Ok::<_, fast_socks5::server::SocksServerError>(())
            });
        }
    });
    (url, tunnels)
}

struct Person {
    identity: Identity,
    node: Arc<Node>,
}

async fn person(settings: &Settings) -> Person {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    let node = Node::start(&device, Saved::new(Some(list), Circle::default()), settings).await.unwrap();
    Person { identity, node }
}

async fn relayed(node: &Node) -> iroh::EndpointAddr {
    timeout(Duration::from_secs(20), async {
        loop {
            let addr = node.addr();
            if addr.relay_urls().next().is_some() {
                return addr;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("a home relay")
}

async fn next(node: &Node) -> (Option<PersonId>, Message) {
    let (peer, message) = timeout(Duration::from_secs(20), node.next_message()).await.expect("a message").expect("open");
    (peer.person(), message)
}

#[tokio::test]
async fn friends_behind_a_socks5_proxy_talk_through_a_relay_and_nothing_else() {
    let (_relay, url) = relay().await;
    let (proxy, tunnels) = socks().await;
    let proxy = Some(Proxy::parse(&proxy).unwrap());
    let stranger = Settings { relays: Relays::Own(vec![format!("{url}/?token=guess")]), proxy: proxy.clone(), ..Settings::default() };
    let settings = Settings { relays: Relays::Own(vec![format!("{url}/?token={TOKEN}")]), proxy, dht: true, ..Settings::default() };
    let outsider = person(&stranger).await;
    let (sakura, haru) = (person(&settings).await, person(&settings).await);
    let (sakura_addr, haru_addr) = (relayed(&sakura.node).await, relayed(&haru.node).await);
    assert_eq!(sakura_addr.ip_addrs().count() + haru_addr.ip_addrs().count(), 0, "no direct addresses behind a proxy");
    sakura.node.learn(haru_addr);
    haru.node.learn(sakura_addr);

    sakura.node.request(&haru.node.invite().unwrap(), "Sakura".into()).await.unwrap();
    assert_eq!(next(&haru.node).await, (Some(sakura.identity.id()), Message::Request { name: "Sakura".into() }));
    haru.node.accept(sakura.identity.id(), "Haru".into()).await.unwrap();
    assert_eq!(next(&sakura.node).await, (Some(haru.identity.id()), Message::Accept { name: "Haru".into() }));
    sakura.node.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.unwrap();
    assert_eq!(next(&haru.node).await.1, Message::Presence(Presence::Online));
    assert!(tunnels.load(Ordering::SeqCst) >= 2, "both relay connections went through the proxy");
    outsider.node.learn(relayed(&haru.node).await);
    assert!(
        outsider.node.request(&haru.node.invite().unwrap(), "Outsider".into()).await.is_err(),
        "a relay with a token refuses a wrong one"
    );
}

#[tokio::test]
async fn a_proxy_without_relays_is_refused() {
    let settings = Settings { relays: Relays::None, proxy: Some(Proxy::parse("socks5h://127.0.0.1:9").unwrap()), ..Settings::default() };
    let started = Node::start(&Device::generate(), Saved::new(None, Circle::default()), &settings).await;
    assert!(matches!(started, Err(burrow::Error::Refused(_))));
}
