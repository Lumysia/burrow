use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

use burrow::{Circle, Device, DeviceEntry, Identity, Message, Node, PersonId, Presence, Proxy, Relays, Route, Saved, Settings};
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
    let proxy = Route::fixed(Some(Proxy::parse(&proxy).unwrap()));
    let stranger = Settings {
        relays: Relays::Own(vec![format!("{url}/?token=guess")]),
        proxy: proxy.clone(),
        direct_too: false,
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        ..Settings::default()
    };
    let settings = Settings {
        relays: Relays::Own(vec![format!("{url}/?token={TOKEN}")]),
        proxy,
        dht: true,
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        ..Settings::default()
    };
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
async fn a_picked_up_proxy_carries_the_relay_and_leaves_direct_paths_open() {
    let (_relay, url) = relay().await;
    let (proxy, tunnels) = socks().await;
    let settings = Settings {
        relays: Relays::Own(vec![format!("{url}/?token={TOKEN}")]),
        proxy: Route::fixed(Some(Proxy::parse(&proxy).unwrap())),
        direct_too: true,
        dht: false,
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        ..Settings::default()
    };
    let (sakura, haru) = (person(&settings).await, person(&settings).await);
    let (sakura_addr, haru_addr) = (relayed(&sakura.node).await, relayed(&haru.node).await);
    assert!(sakura_addr.ip_addrs().count() > 0 && haru_addr.ip_addrs().count() > 0, "direct addresses stay");
    assert!(tunnels.load(Ordering::SeqCst) >= 2, "the relay connections went through the proxy");
    sakura.node.learn(haru_addr);
    haru.node.learn(sakura_addr);
    sakura.node.request(&haru.node.invite().unwrap(), "Sakura".into()).await.unwrap();
    assert_eq!(next(&haru.node).await, (Some(sakura.identity.id()), Message::Request { name: "Sakura".into() }));
    let none = Settings { relays: Relays::None, ..settings };
    assert!(
        Node::start(&Device::generate(), Saved::new(None, Circle::default()), &none).await.is_ok(),
        "no relays: the proxy is simply not used"
    );
}

#[tokio::test]
async fn a_system_proxy_that_appears_later_carries_the_relay_from_then_on() {
    let (_relay, url) = relay().await;
    let (proxy, tunnels) = socks().await;
    let system = Arc::new(std::sync::Mutex::new(None::<Proxy>));
    let read = system.clone();
    let settings = Settings {
        relays: Relays::Own(vec![format!("{url}/?token={TOKEN}")]),
        proxy: Route::following(move || read.lock().unwrap().clone()),
        direct_too: true,
        dht: false,
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        ..Settings::default()
    };
    let sakura = person(&settings).await;
    relayed(&sakura.node).await;
    assert_eq!(tunnels.load(Ordering::SeqCst), 0, "no system proxy yet: the relay is reached directly");
    *system.lock().unwrap() = Some(Proxy::parse(&proxy).unwrap());
    sakura.node.follow_proxy_now().await;
    assert_eq!(sakura.node.settings().proxy.proxy(), Some(Proxy::parse(&proxy).unwrap()));
    eventually(async || (tunnels.load(Ordering::SeqCst) > 0).then_some(())).await;
}

#[tokio::test]
async fn a_proxy_without_relays_is_refused() {
    let settings = Settings {
        relays: Relays::None,
        proxy: Route::fixed(Some(Proxy::parse("socks5h://127.0.0.1:9").unwrap())),
        direct_too: false,
        pkarr: Vec::new(),
        nostr: Vec::new(),
        lan: false,
        ..Settings::default()
    };
    let started = Node::start(&Device::generate(), Saved::new(None, Circle::default()), &settings).await;
    assert!(matches!(started, Err(burrow::Error::Refused(_))));
}

async fn eventually<T>(mut attempt: impl AsyncFnMut() -> Option<T>) -> T {
    for _ in 0..60 {
        if let Some(value) = attempt().await {
            return value;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    panic!("never happened");
}

#[tokio::test]
async fn friends_find_each_other_through_a_nostr_relay_with_the_dht_off() {
    let relay = nostr_sdk::local_relay::LocalRelay::new();
    relay.run().await.unwrap();
    let settings = Settings {
        relays: Relays::None,
        dht: false,
        pkarr: Vec::new(),
        nostr: vec![relay.url().await.to_string()],
        lan: false,
        ..Settings::default()
    };
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Tablet".into(), added: 0 }]);
    let haru = Person { identity, node: Node::start(&device, Saved::new(Some(list), Circle::default()), &settings).await.unwrap() };
    let sakura = person(&settings).await;

    let invite = haru.node.invite().unwrap();
    eventually(async || sakura.node.request(&invite, "Sakura".into()).await.ok()).await;
    assert_eq!(next(&haru.node).await, (Some(sakura.identity.id()), Message::Request { name: "Sakura".into() }));
    haru.node.accept(sakura.identity.id(), "Haru".into()).await.unwrap();
    assert_eq!(next(&sakura.node).await, (Some(haru.identity.id()), Message::Accept { name: "Haru".into() }));

    let saved = haru.node.saved();
    let before = haru.node.addr();
    haru.node.close().await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    let haru = Person { identity: haru.identity, node: Node::start(&device, saved, &settings).await.unwrap() };
    assert_ne!(haru.node.addr().ip_addrs().collect::<Vec<_>>(), before.ip_addrs().collect::<Vec<_>>(), "a new address after the restart");
    eventually(async || sakura.node.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.ok()).await;
    assert_eq!(next(&haru.node).await.1, Message::Presence(Presence::Online));
}

#[tokio::test]
async fn an_address_on_a_nostr_relay_is_found_only_with_the_secret() {
    let relay = nostr_sdk::local_relay::LocalRelay::new();
    relay.run().await.unwrap();
    let records = burrow::Records::on_nostr(&[relay.url().await.to_string()], Default::default()).unwrap();
    let device = Device::generate();
    let addr = iroh::EndpointAddr::new(device.endpoint()).with_ip_addr("192.0.2.7:4433".parse().unwrap());
    records.publish_address(&[1; 32], &addr).await.unwrap();
    assert_eq!(records.find_address(&[1; 32], &device.endpoint()).await, Some(addr));
    assert_eq!(records.find_address(&[2; 32], &device.endpoint()).await, None);
}

#[tokio::test]
async fn friends_on_one_network_find_each_other_with_nothing_else() {
    let heard = Arc::new(std::sync::Mutex::new(std::collections::HashSet::<String>::new()));
    let noted = heard.clone();
    let _listener = swarm_discovery::Discoverer::new_interactive("irohv1".into(), "listener".into())
        .with_callback(move |name: &str, _: &swarm_discovery::Peer| {
            noted.lock().unwrap().insert(name.to_owned());
        })
        .spawn(&tokio::runtime::Handle::current())
        .unwrap();
    let settings = Settings { relays: Relays::None, dht: false, pkarr: Vec::new(), nostr: Vec::new(), lan: true, ..Settings::default() };
    let (sakura, haru) = (person(&settings).await, person(&settings).await);
    let invite = haru.node.invite().unwrap();
    eventually(async || sakura.node.request(&invite, "Sakura".into()).await.ok()).await;
    assert_eq!(next(&haru.node).await, (Some(sakura.identity.id()), Message::Request { name: "Sakura".into() }));
    haru.node.accept(sakura.identity.id(), "Haru".into()).await.unwrap();
    assert_eq!(next(&sakura.node).await, (Some(haru.identity.id()), Message::Accept { name: "Haru".into() }));
    let heard = heard.lock().unwrap().clone();
    assert!(heard.len() > 1, "the listener heard the announcements");
    for id in [sakura.node.id(), haru.node.id()] {
        let forms =
            [id.to_string(), id.to_z32(), data_encoding::BASE32_NOPAD.encode(id.as_bytes()).to_lowercase(), hex::encode(id.as_bytes())];
        assert!(!heard.iter().any(|name| forms.iter().any(|form| name.contains(form.as_str()))), "no device id on the LAN");
    }
}

async fn befriend(a: &Person, b: &Person) {
    a.node.learn(b.node.addr());
    b.node.learn(a.node.addr());
    a.node.request(&b.node.invite().unwrap(), "A".into()).await.unwrap();
    assert!(matches!(next(&b.node).await.1, Message::Request { .. }));
    b.node.accept(a.identity.id(), "B".into()).await.unwrap();
    assert!(matches!(next(&a.node).await.1, Message::Accept { .. }));
}

#[tokio::test]
async fn friends_pass_on_where_a_friend_moved_with_nothing_else() {
    let settings = Settings { relays: Relays::None, dht: false, pkarr: Vec::new(), nostr: Vec::new(), lan: false, ..Settings::default() };
    let (sakura, haru) = (person(&settings).await, person(&settings).await);
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Laptop".into(), added: 0 }]);
    let mio = Person { identity, node: Node::start(&device, Saved::new(Some(list), Circle::default()), &settings).await.unwrap() };
    befriend(&sakura, &haru).await;
    befriend(&sakura, &mio).await;
    befriend(&haru, &mio).await;

    let saved = mio.node.saved();
    mio.node.close().await;
    let mio = Person { identity: mio.identity, node: Node::start(&device, saved, &settings).await.unwrap() };
    mio.node.learn(haru.node.addr());
    mio.node.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.unwrap();
    assert_eq!(next(&haru.node).await.1, Message::Presence(Presence::Online));
    sakura.node.send(haru.identity.id(), &Message::Presence(Presence::Online)).await.unwrap();
    assert_eq!(next(&haru.node).await.1, Message::Presence(Presence::Online));

    sakura.node.send(mio.identity.id(), &Message::Presence(Presence::Online)).await.expect("haru told sakura where mio is now");
    assert_eq!(next(&mio.node).await, (Some(sakura.identity.id()), Message::Presence(Presence::Online)));
}

#[tokio::test]
async fn junk_events_under_a_record_tag_do_not_bury_it() {
    use nostr_sdk::prelude::{Client, EventBuilder, Filter, FinalizeEvent, Keys, Kind, Tag, Timestamp};
    let relay = nostr_sdk::local_relay::LocalRelay::new();
    relay.run().await.unwrap();
    let url = relay.url().await.to_string();
    let records = burrow::Records::on_nostr(std::slice::from_ref(&url), Default::default()).unwrap();
    let device = Device::generate();
    let addr = iroh::EndpointAddr::new(device.endpoint()).with_ip_addr("192.0.2.7:4433".parse().unwrap());
    records.publish_address(&[1; 32], &addr).await.unwrap();

    let client = Client::default();
    client.add_relay(&url).await.unwrap();
    client.connect().and_wait(Duration::from_secs(5)).await;
    let seen = client.fetch_events(Filter::new().kind(Kind::Custom(30078))).timeout(Duration::from_secs(5)).await.unwrap();
    let tag = seen.first().unwrap().tags.identifier().unwrap();
    for n in 0..40u64 {
        let junk = EventBuilder::new(Kind::Custom(30078), "junk")
            .tag(Tag::identifier(tag.clone()))
            .custom_created_at(Timestamp::from(Timestamp::now().as_secs() + 60 + n))
            .finalize(&Keys::generate())
            .unwrap();
        client.send_event(&junk).await.unwrap();
    }
    assert_eq!(records.find_address(&[1; 32], &device.endpoint()).await, Some(addr));
}

#[tokio::test]
async fn my_own_devices_on_one_network_link_with_nothing_else() {
    let settings = Settings { relays: Relays::None, dht: false, pkarr: Vec::new(), nostr: Vec::new(), lan: true, ..Settings::default() };
    let (identity, mac, ipad) = (Identity::generate(), Device::generate(), Device::generate());
    let list = identity.list(vec![
        DeviceEntry { device: mac.public(), label: "Mac".into(), added: 0 },
        DeviceEntry { device: ipad.public(), label: "iPad".into(), added: 0 },
    ]);
    let circle = Circle::default();
    let on_mac = Node::start(&mac, Saved::new(Some(list.clone()), circle.clone()), &settings).await.unwrap();
    let on_ipad = Node::start(&ipad, Saved::new(Some(list), circle), &settings).await.unwrap();
    eventually(async || {
        on_mac.catch_up().await;
        on_ipad.catch_up().await;
        (on_mac.connected(&ipad.endpoint()) && on_ipad.connected(&mac.endpoint())).then_some(())
    })
    .await;
}

#[tokio::test]
async fn my_own_devices_find_each_other_through_a_friend_with_nothing_else() {
    let settings = Settings { relays: Relays::None, dht: false, pkarr: Vec::new(), nostr: Vec::new(), lan: false, ..Settings::default() };
    let (identity, mac, ipad) = (Identity::generate(), Device::generate(), Device::generate());
    let list = identity.list(vec![
        DeviceEntry { device: mac.public(), label: "Mac".into(), added: 0 },
        DeviceEntry { device: ipad.public(), label: "iPad".into(), added: 0 },
    ]);
    let on_mac = Node::start(&mac, Saved::new(Some(list.clone()), Circle::default()), &settings).await.unwrap();
    let on_ipad = Node::start(&ipad, Saved::new(Some(list.clone()), Circle::default()), &settings).await.unwrap();
    on_mac.learn(on_ipad.addr());
    on_ipad.learn(on_mac.addr());
    let livia = Person { identity, node: on_mac.clone() };
    let haru = person(&settings).await;
    befriend(&livia, &haru).await;
    eventually(async || {
        on_ipad.catch_up().await;
        on_ipad.circle().friend(&haru.identity.id()).is_some().then_some(())
    })
    .await;
    let (mac_saved, ipad_saved) = (on_mac.saved(), on_ipad.saved());
    on_mac.close().await;
    on_ipad.close().await;
    drop(livia);

    let on_mac = Node::start(&mac, mac_saved, &settings).await.unwrap();
    let on_ipad = Node::start(&ipad, ipad_saved, &settings).await.unwrap();
    for node in [&on_mac, &on_ipad] {
        node.learn(haru.node.addr());
        haru.node.learn(node.addr());
    }
    eventually(async || {
        on_mac.catch_up().await;
        on_ipad.catch_up().await;
        (on_mac.connected(&ipad.endpoint()) && on_ipad.connected(&mac.endpoint())).then_some(())
    })
    .await;
}
