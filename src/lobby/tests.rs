use std::time::Duration;

use iroh_relay::server::{RelayConfig, RelayUrls, Server, ServerConfig};
use tokio::time::timeout;

use super::*;
use crate::{Relays, RoomEvent};

struct Net {
    _relay: Server,
    _nostr: nostr_sdk::local_relay::LocalRelay,
    settings: Settings,
}

async fn net() -> Net {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let mut relay = RelayConfig::from_http_listener(listener).unwrap();
    relay.relay_urls = Some(RelayUrls::new([url.parse().unwrap()]).unwrap());
    let mut config = ServerConfig::default();
    config.relay = Some(relay);
    let relay = Server::spawn(config).await.unwrap();
    let nostr = nostr_sdk::local_relay::LocalRelay::new();
    nostr.run().await.unwrap();
    let settings = Settings {
        relays: Relays::Own(vec![url]),
        dht: false,
        pkarr: Vec::new(),
        nostr: vec![nostr.url().await.to_string()],
        lan: false,
        ..Settings::default()
    };
    Net { _relay: relay, _nostr: nostr, settings }
}

async fn next(watch: &Watch) -> Change {
    timeout(Duration::from_secs(20), watch.next()).await.expect("a change").expect("watching")
}

async fn listed(watch: &Watch) -> Listing {
    match next(watch).await {
        Change::Listed(listing) => listing,
        other => panic!("expected a listing, got {other:?}"),
    }
}

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    timeout(Duration::from_secs(20), async {
        while !done() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("timed out waiting: {what}"));
}

#[tokio::test]
async fn strangers_find_a_listing_join_through_the_relay_and_see_it_go() {
    let Net { settings, _relay, _nostr } = net().await;
    let watch = Watch::start(&settings, b"puzzle:3").unwrap();
    let elsewhere = Watch::start(&settings, b"puzzle:4").unwrap();
    let also = Watch::start(&settings, b"puzzle:3-deluxe").unwrap();
    let topics = [b"puzzle:3".to_vec(), b"puzzle:3-deluxe".to_vec(), b"puzzle:3".to_vec()];
    let host = host(&settings, None, &topics, 3, b"cozy table".to_vec(), "Mio".into()).await.unwrap();
    assert!(host.is_public());
    assert_eq!(listed(&also).await.id, host.members()[0].device, "the same room under its other topic");

    let listing = listed(&watch).await;
    assert_eq!(
        (listing.id, listing.places, listing.free, listing.payload.as_slice()),
        (host.members()[0].device, 3, 2, &b"cozy table"[..])
    );
    assert_eq!(listing.ticket.addr().ip_addrs().count(), 0, "a listing names no IP address");
    let ticket = Ticket::from_bytes(&listing.ticket.to_bytes()).unwrap();

    let kaito = join(&settings, &ticket, "Kaito".into()).await.unwrap();
    until("Kaito in the roster", || host.members().len() == 2).await;
    assert!(kaito.is_public());
    until("a measured path to the host", || !kaito.paths().is_empty()).await;
    let relayed = kaito.paths();
    assert_eq!(relayed[0].relay.as_deref(), Some("127.0.0.1"), "a public room is relayed, and says through which relay");
    assert_eq!(listed(&watch).await.free, 1);

    host.set_payload(b"almost full".to_vec()).unwrap();
    assert_eq!(listed(&watch).await.payload, b"almost full");

    let rin = join(&settings, &ticket, "Rin".into()).await.unwrap();
    until("Rin in the roster", || host.members().len() == 3).await;
    assert!(join(&settings, &ticket, "Sora".into()).await.is_err(), "no place left");

    host.kick(rin.slot()).unwrap();
    let ended = timeout(Duration::from_secs(10), async {
        loop {
            if let Some(RoomEvent::Ended { reason }) = rin.next_event().await {
                return reason;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(ended, "kicked by the host");
    assert_eq!(host.members().len(), 2);

    kaito.ignore(HOST_SLOT, true).unwrap();
    host.send_datagram(crate::EVERYONE, b"quiet").unwrap();
    assert!(timeout(Duration::from_millis(500), kaito.next_datagram()).await.is_err(), "an ignored member is not heard");
    kaito.ignore(HOST_SLOT, false).unwrap();
    host.send_datagram(crate::EVERYONE, b"hello").unwrap();
    assert_eq!(timeout(Duration::from_secs(10), kaito.next_datagram()).await.unwrap().unwrap(), (HOST_SLOT, b"hello".to_vec()));

    host.close();
    loop {
        match next(&watch).await {
            Change::Gone(id) => break assert_eq!(id, listing.id),
            Change::Listed(_) => {}
        }
    }
    loop {
        if next(&also).await == Change::Gone(listing.id) {
            break;
        }
    }
    assert!(timeout(Duration::from_millis(300), elsewhere.next()).await.is_err(), "another topic hears nothing");
}

const HOST_SLOT: u16 = crate::HOST;

async fn flaky_proxy(port: u16, refusals: usize) -> crate::Route {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let left = Arc::new(std::sync::atomic::AtomicUsize::new(refusals));
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let left = left.clone();
            tokio::spawn(async move {
                let mut head = Vec::new();
                while !head.ends_with(b"\r\n\r\n") {
                    head.push(stream.read_u8().await?);
                }
                let head = String::from_utf8_lossy(&head).into_owned();
                let target = head.split(' ').nth(1).unwrap_or_default().to_owned();
                let refuse = target.ends_with(&format!(":{port}"))
                    && left
                        .try_update(std::sync::atomic::Ordering::SeqCst, std::sync::atomic::Ordering::SeqCst, |n| n.checked_sub(1))
                        .is_ok();
                if refuse {
                    return stream.write_all(b"HTTP/1.1 503 Service Unavailable\r\n\r\n").await;
                }
                let mut upstream = tokio::net::TcpStream::connect(target).await?;
                stream.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n").await?;
                tokio::io::copy_bidirectional(&mut stream, &mut upstream).await.map(|_| ())
            });
        }
    });
    crate::Route::fixed(Some(crate::Proxy::parse(&url).unwrap()))
}

fn nostr_port(settings: &Settings) -> u16 {
    url::Url::parse(&settings.nostr[0]).unwrap().port().unwrap()
}

#[tokio::test]
async fn a_watch_behind_a_proxy_that_refuses_at_times_finds_a_listing_at_once() {
    let Net { settings, _relay, _nostr } = net().await;
    let _host = host(&settings, None, &[b"kart:2".to_vec()], 4, Vec::new(), "Mio".into()).await.unwrap();
    let flaky = Settings { proxy: flaky_proxy(nostr_port(&settings), 4).await, ..settings.clone() };
    let watch = Watch::start(&flaky, b"kart:2").unwrap();
    let found = timeout(Duration::from_secs(10), watch.next()).await.expect("found despite four refusals, without backing off");
    assert!(matches!(found, Some(Change::Listed(_))), "{found:?}");
}

#[tokio::test]
async fn a_host_behind_a_proxy_that_refuses_at_times_still_lists_its_room() {
    let Net { settings, _relay, _nostr } = net().await;
    let flaky = Settings { proxy: flaky_proxy(nostr_port(&settings), 3).await, ..settings.clone() };
    let watch = Watch::start(&settings, b"kart:3").unwrap();
    let _host = host(&flaky, None, &[b"kart:3".to_vec()], 4, Vec::new(), "Mio".into()).await.unwrap();
    assert!(matches!(next(&watch).await, Change::Listed(_)));
}

#[tokio::test]
async fn a_public_room_needs_relays_and_nostr_and_sane_places() {
    let Net { settings, _relay, _nostr } = net().await;
    let no_relays = Settings { relays: Relays::None, ..settings.clone() };
    assert!(matches!(host(&no_relays, None, &[b"t".to_vec()], 4, Vec::new(), "Mio".into()).await, Err(Error::Refused(_))));
    let no_nostr = Settings { pkarr: Vec::new(), nostr: Vec::new(), ..settings.clone() };
    assert!(matches!(host(&no_nostr, None, &[b"t".to_vec()], 4, Vec::new(), "Mio".into()).await, Err(Error::Refused(_))));
    assert!(Watch::start(&no_nostr, b"t").is_err());
    assert!(host(&settings, None, &[b"t".to_vec()], 1, Vec::new(), "Mio".into()).await.is_err());
    assert!(host(&settings, None, &[], 4, Vec::new(), "Mio".into()).await.is_err(), "at least one topic");
    let many: Vec<Vec<u8>> = (0..=MAX_TOPICS).map(|n| vec![n as u8]).collect();
    assert!(host(&settings, None, &many, 4, Vec::new(), "Mio".into()).await.is_err(), "at most MAX_TOPICS");
    assert!(host(&settings, None, &[b"t".to_vec()], 4, vec![0; MAX_PAYLOAD + 1], "Mio".into()).await.is_err());
}

fn listing(id: EndpointId, updated: u64) -> Listing {
    Listing { id, places: 4, free: 2, payload: Vec::new(), updated, ticket: Ticket { host: id, relay: None, secret: [0; 32] } }
}

#[test]
fn a_watch_keeps_the_newest_and_forgets_what_closed_or_expired() {
    let (a, b) = (Device::generate().endpoint(), Device::generate().endpoint());
    let mut board = watch::Board::default();
    let read = |listing: Listing, open: bool, author: u8| Read { expires: listing.updated + EXPIRY, listing, open, author: [author; 32] };
    assert!(matches!(board.take(read(listing(a, 10), true, 1)), Some(Change::Listed(_))));
    assert!(board.take(read(listing(a, 10), true, 1)).is_none(), "a copy from another relay");
    assert!(board.take(read(listing(a, 9), true, 1)).is_none(), "an older one");
    assert!(board.take(read(listing(b, 11), true, 1)).is_none(), "one listing per Nostr key");
    assert_eq!(board.take(read(listing(a, 12), false, 1)), Some(Change::Gone(a)));
    assert!(board.take(read(listing(a, 11), true, 1)).is_none(), "nothing older comes back after a close");
    assert!(matches!(board.take(read(listing(b, 20), true, 2)), Some(Change::Listed(_))));
    assert_eq!(board.sweep(20 + EXPIRY), vec![Change::Gone(b)]);
}

#[test]
fn a_listing_is_stamped_after_the_one_before() {
    let stamps = Stamps::default();
    assert_eq!([stamps.next(10), stamps.next(10), stamps.next(9), stamps.next(20)], [10, 11, 12, 20]);
}

#[tokio::test]
async fn a_throwaway_node_has_no_ip_address() {
    let Net { settings, _relay, _nostr } = net().await;
    let (node, _) = throwaway(&Settings { proxy: crate::Route::default(), ..settings }, None).await.unwrap();
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(node.addr().ip_addrs().count(), 0);
}

#[tokio::test]
async fn a_room_host_starts_on_the_relay_its_own_node_is_home_on() {
    let Net { settings, _relay, _nostr } = net().await;
    let Relays::Own(ours) = settings.relays.clone() else { unreachable!() };
    let main = throwaway(&settings, None).await.unwrap().0;
    let home = home_relay(&main).await.expect("a home relay");
    until("connected", || near(&main).is_some()).await;
    let both = Settings { relays: Relays::Own(vec![ours[0].clone(), "https://relay.example.org/".into()]), ..settings };
    let (node, _) = throwaway(&both, near(&main)).await.unwrap();
    let urls: Vec<RelayUrl> = node.relays().urls();
    assert_eq!(urls, vec![home]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn without_nostr_a_room_is_listed_on_the_dht_and_found_there() {
    let Net { settings, _relay, _nostr } = net().await;
    let testnet = n0_mainline::Testnet::new(5).await.unwrap();
    listed_and_found_without_nostr(Settings {
        dht: true,
        bootstrap: testnet.bootstrap.clone(),
        pkarr: Vec::new(),
        nostr: Vec::new(),
        ..settings
    })
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn without_nostr_or_the_dht_a_room_is_listed_on_a_pkarr_relay_and_found_there() {
    let Net { settings, _relay, _nostr } = net().await;
    let pkarr = crate::board::local_pkarr_relay().await;
    listed_and_found_without_nostr(Settings { dht: false, pkarr: vec![pkarr.url.clone()], nostr: Vec::new(), ..settings }).await;
}

async fn listed_and_found_without_nostr(settings: Settings) {
    let watch = Watch::start(&settings, b"chess").unwrap();
    let also = Watch::start(&settings, b"chess960").unwrap();
    let host = host(&settings, None, &[b"chess".to_vec(), b"chess960".to_vec()], 2, b"blitz".to_vec(), "Mio".into()).await.unwrap();
    let listing = listed(&watch).await;
    assert_eq!(listed(&also).await.id, listing.id, "listed under both topics");
    assert_eq!((listing.id, listing.payload.as_slice()), (host.members()[0].device, &b"blitz"[..]));
    let kaito = join(&settings, &listing.ticket, "Kaito".into()).await.unwrap();
    until("Kaito in the roster", || host.members().len() == 2).await;
    host.close();
    for watching in [&watch, &also] {
        loop {
            if next(watching).await == Change::Gone(listing.id) {
                break;
            }
        }
    }
    kaito.close();
}
