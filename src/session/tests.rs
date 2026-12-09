use iroh::{Endpoint, RelayMode, endpoint::presets};

use super::*;
use crate::{DeviceEntry, Identity};

async fn endpoint(device: &Device) -> Endpoint {
    Endpoint::builder(presets::Minimal)
        .secret_key(device.endpoint_secret().clone())
        .alpns(vec![ALPN.to_vec()])
        .relay_mode(RelayMode::Disabled)
        .bind()
        .await
        .unwrap()
}

fn person() -> Local {
    let (identity, device) = (Identity::generate(), Device::generate());
    let list = identity.list(vec![DeviceEntry { device: device.public(), label: "Phone".into(), added: 0 }]);
    Local { device, list: Some(list), ticket: None, tickets: Vec::new(), capabilities: capabilities() }
}

struct Pair {
    dialled: Result<Session, Error>,
    accepted: Result<Session, Error>,
    dialler: Local,
    listener: Local,
    _endpoints: (Endpoint, Endpoint),
}

async fn pair(admit: bool) -> Pair {
    let (dialler, listener) = (person(), person());
    let (a, b) = (endpoint(&dialler.device).await, endpoint(&listener.device).await);
    let accepting = {
        let (b, listener) = (b.clone(), listener.clone());
        tokio::spawn(async move {
            let connection = b.accept().await.unwrap().await.unwrap();
            Session::accept(connection, &listener, HANDSHAKE_TIME, |_| admit).await
        })
    };
    let connection = a.connect(b.addr(), ALPN).await.unwrap();
    let dialled = Session::dial(connection, &dialler, Purpose::Room).await;
    Pair { dialled, accepted: accepting.await.unwrap(), dialler, listener, _endpoints: (a, b) }
}

async fn talk() {
    let Pair { dialled, accepted, dialler, listener, _endpoints } = pair(true).await;
    let (dialled, accepted) = (dialled.unwrap(), accepted.unwrap());
    assert_eq!(dialled.peer().person(), None, "a room host shows its person only inside the room");
    assert_eq!(dialled.peer().device, listener.device.public());
    assert_eq!(accepted.peer().person(), dialler.list.as_ref().map(DeviceList::person));
    assert_eq!(accepted.peer().purpose, Purpose::Room);
    assert_eq!(dialled.peer().capabilities, capabilities());

    let mut out = dialled.open_uni().await.unwrap();
    out.send(b"hello").await.unwrap();
    out.send(&vec![9; 200_000]).await.unwrap();
    out.finish().await.unwrap();
    let mut incoming = accepted.accept_uni().await.unwrap();
    assert_eq!(incoming.recv().await.unwrap().unwrap(), b"hello");
    assert_eq!(incoming.read_all(1 << 20).await.unwrap().len(), 200_000);

    let (mut out, mut back) = accepted.open_bi().await.unwrap();
    out.send(b"ping").await.unwrap();
    let (mut reply, mut incoming) = dialled.accept_bi().await.unwrap();
    assert_eq!(incoming.recv().await.unwrap().unwrap(), b"ping");
    reply.send(b"pong").await.unwrap();
    reply.finish().await.unwrap();
    assert_eq!(back.read_all(16).await.unwrap(), b"pong");

    dialled.send_datagram(b"quick").unwrap();
    assert_eq!(accepted.read_datagram().await.unwrap(), b"quick");
}

#[test]
fn a_session_fits_a_small_stack() {
    std::thread::Builder::new()
        .stack_size(512 * 1024)
        .spawn(|| tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(talk()))
        .unwrap()
        .join()
        .unwrap();
}

#[test]
fn a_datagram_counter_opens_once() {
    let mut window = Window::default();
    assert!(window.fresh(5));
    assert!(!window.fresh(5), "a replay");
    assert!(window.fresh(3), "late but new");
    assert!(!window.fresh(3));
    assert!(window.fresh(5 + WINDOW));
    assert!(!window.fresh(5), "fell out of the window");
    assert!(window.fresh(4 + WINDOW));
}

#[test]
fn a_replayed_datagram_is_dropped() {
    tokio::runtime::Runtime::new().unwrap().block_on(async {
        let Pair { dialled, accepted, _endpoints, .. } = pair(true).await;
        let (dialled, accepted) = (dialled.unwrap(), accepted.unwrap());
        let counter = 0u64;
        let sealed = aead_seal(&dialled.datagram_key(&dialled.keys.send), counter, &[], b"once");
        let packet = Bytes::from([counter.to_be_bytes().as_slice(), &sealed].concat());
        dialled.connection.send_datagram(packet.clone()).unwrap();
        assert_eq!(accepted.read_datagram().await.unwrap(), b"once");
        dialled.connection.send_datagram(packet).unwrap();
        dialled.datagrams.store(1, Ordering::Relaxed);
        dialled.send_datagram(b"twice?").unwrap();
        assert_eq!(accepted.read_datagram().await.unwrap(), b"twice?", "the replay was skipped");
    });
}

#[tokio::test]
async fn a_refused_dialler_hears_it() {
    let Pair { dialled, accepted, .. } = pair(false).await;
    assert!(matches!(dialled, Err(Error::Refused(_))));
    assert!(matches!(accepted, Err(Error::Handshake(_))));
}

#[test]
fn a_cut_stream_is_not_an_ended_one() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let Pair { dialled, accepted, _endpoints, .. } = pair(true).await;
        let (dialled, accepted) = (dialled.unwrap(), accepted.unwrap());
        let mut out = dialled.open_uni().await.unwrap();
        out.send(b"half").await.unwrap();
        out.stream.finish().unwrap();
        let mut incoming = accepted.accept_uni().await.unwrap();
        assert_eq!(incoming.recv().await.unwrap().unwrap(), b"half");
        assert!(incoming.recv().await.is_err());
    });
}
