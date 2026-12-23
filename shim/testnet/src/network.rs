use std::{
    collections::HashMap,
    io,
    net::Ipv4Addr,
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
    time::Duration,
};

use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};

use iroh::{RelayConfig, RelayMap, RelayMode, RelayUrl, endpoint::presets};
use iroh_relay::server::{RelayConfig as ServerRelay, RelayUrls, Server, ServerConfig};
use rustls::crypto::{CryptoProvider, aws_lc_rs};
use tokio::sync::Mutex;

use burrow_shim::{
    EndpointAddress, endpoint,
    proxy::{connect, http_tunnel},
};

use crate::TestnetError;

#[derive(uniffi::Object)]
pub struct LocalRelay {
    url: String,
    server: Mutex<Option<Server>>,
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalRelay {
    #[uniffi::constructor]
    pub async fn start() -> Result<Arc<Self>, TestnetError> {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").map_err(TestnetError::new)?;
        let url = format!("http://{}/", listener.local_addr().map_err(TestnetError::new)?);
        let mut relay = ServerRelay::from_http_listener(listener).map_err(TestnetError::new)?;
        relay.relay_urls = Some(RelayUrls::new([url.parse().map_err(TestnetError::new)?]).map_err(TestnetError::new)?);
        let mut config = ServerConfig::default();
        config.relay = Some(relay);
        let server = Server::spawn(config).await.map_err(TestnetError::new)?;
        Ok(Arc::new(Self { url, server: Mutex::new(Some(server)) }))
    }

    pub fn url(&self) -> String {
        self.url.clone()
    }

    pub async fn stop(&self) {
        if let Some(server) = self.server.lock().await.take() {
            let _ = server.shutdown().await;
        }
    }
}

#[derive(uniffi::Record)]
pub struct PeerAddress {
    pub id: Vec<u8>,
    pub relays: Vec<String>,
    pub direct: Vec<String>,
}

#[derive(uniffi::Object)]
pub struct ClassicalPeer {
    inner: iroh::Endpoint,
    alpn: Vec<u8>,
}

#[uniffi::export(async_runtime = "tokio")]
impl ClassicalPeer {
    #[uniffi::constructor]
    pub async fn start(relay: String, alpn: Vec<u8>) -> Result<Arc<Self>, TestnetError> {
        let classical = CryptoProvider { kx_groups: vec![aws_lc_rs::kx_group::X25519], ..aws_lc_rs::default_provider() };
        let url: RelayUrl = relay.parse().map_err(TestnetError::new)?;
        let inner = iroh::Endpoint::builder(presets::Minimal)
            .crypto_provider(Arc::new(classical))
            .alpns(vec![alpn.clone()])
            .relay_mode(RelayMode::Custom(RelayMap::from_iter([RelayConfig::from(url)])))
            .clear_address_lookup()
            .bind()
            .await
            .map_err(TestnetError::new)?;
        Ok(Arc::new(Self { inner, alpn }))
    }

    pub async fn address(&self) -> PeerAddress {
        let _ = tokio::time::timeout(PATIENCE, self.inner.online()).await;
        let EndpointAddress { id, relays, direct } = endpoint::address(self.inner.addr());
        PeerAddress { id, relays, direct }
    }

    pub async fn dial(&self, to: PeerAddress) -> bool {
        let PeerAddress { id, relays, direct } = to;
        let Ok(addr) = endpoint::endpoint_addr(&EndpointAddress { id, relays, direct }) else { return false };
        matches!(tokio::time::timeout(PATIENCE, self.inner.connect(addr, &self.alpn)).await, Ok(Ok(_)))
    }

    pub async fn accepts_one(&self) -> bool {
        let attempt = async {
            let incoming = self.inner.accept().await?;
            incoming.await.ok()
        };
        matches!(tokio::time::timeout(PATIENCE, attempt).await, Ok(Some(_)))
    }

    pub async fn close(&self) {
        self.inner.close().await;
    }
}

const PATIENCE: Duration = Duration::from_secs(5);

#[derive(uniffi::Object)]
pub struct LocalDht {
    testnet: Mutex<Option<n0_mainline::Testnet>>,
    bootstrap: Vec<String>,
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalDht {
    #[uniffi::constructor]
    pub async fn start(nodes: u32) -> Result<Arc<Self>, TestnetError> {
        let testnet = n0_mainline::Testnet::new(nodes as usize).await.map_err(TestnetError::new)?;
        let bootstrap = testnet.bootstrap.clone();
        Ok(Arc::new(Self { testnet: Mutex::new(Some(testnet)), bootstrap }))
    }

    pub fn bootstrap(&self) -> Vec<String> {
        self.bootstrap.clone()
    }

    pub async fn stop(&self) {
        self.testnet.lock().await.take();
    }
}

#[derive(uniffi::Object)]
pub struct LocalBoardServer {
    url: String,
    running: Mutex<Option<(tokio::sync::oneshot::Sender<()>, tokio::task::JoinHandle<()>)>>,
}

impl LocalBoardServer {
    fn serve<F, C>(listener: tokio::net::TcpListener, url: String, connection: C) -> Arc<Self>
    where
        C: Fn(tokio::net::TcpStream) -> F + Send + 'static,
        F: std::future::Future<Output = ()> + Send + 'static,
    {
        let (stop, mut stopped) = tokio::sync::oneshot::channel::<()>();
        let task = tokio::spawn(async move {
            let mut connections = tokio::task::JoinSet::new();
            loop {
                tokio::select! {
                    _ = &mut stopped => break,
                    accepted = listener.accept() => match accepted {
                        Ok((stream, _)) => {
                            connections.spawn(connection(stream));
                        }
                        Err(_) => break,
                    },
                    Some(_) = connections.join_next(), if !connections.is_empty() => {}
                }
            }
            drop(listener);
            connections.shutdown().await;
        });
        Arc::new(Self { url, running: Mutex::new(Some((stop, task))) })
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalBoardServer {
    #[uniffi::constructor]
    pub async fn nostr() -> Result<Arc<Self>, TestnetError> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.map_err(TestnetError::new)?;
        let url = format!("ws://{}", listener.local_addr().map_err(TestnetError::new)?);
        let events = Arc::new(std::sync::Mutex::new(Vec::<nostr::prelude::Event>::new()));
        Ok(Self::serve(listener, url, move |stream| serve_nostr(stream, events.clone())))
    }

    #[uniffi::constructor]
    pub async fn mute_nostr() -> Result<Arc<Self>, TestnetError> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.map_err(TestnetError::new)?;
        let url = format!("ws://{}", listener.local_addr().map_err(TestnetError::new)?);
        Ok(Self::serve(listener, url, async |_stream| std::future::pending().await))
    }

    #[uniffi::constructor]
    pub async fn pkarr() -> Result<Arc<Self>, TestnetError> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.map_err(TestnetError::new)?;
        let url = format!("http://{}/", listener.local_addr().map_err(TestnetError::new)?);
        let records = Arc::new(std::sync::Mutex::new(HashMap::<String, Vec<u8>>::new()));
        Ok(Self::serve(listener, url, move |stream| serve_pkarr(stream, records.clone())))
    }

    pub fn url(&self) -> String {
        self.url.clone()
    }

    pub async fn stop(&self) {
        if let Some((stop, task)) = self.running.lock().await.take() {
            let _ = stop.send(());
            let _ = task.await;
        }
    }
}

async fn serve_nostr(stream: tokio::net::TcpStream, events: Arc<std::sync::Mutex<Vec<nostr::prelude::Event>>>) {
    use futures_util::{SinkExt, StreamExt};
    use nostr::prelude::{ClientMessage, MatchEventOptions, RelayMessage};
    let Ok((_, mut socket)) = tokio_websockets::ServerBuilder::new().accept(stream).await else { return };
    while let Some(Ok(message)) = socket.next().await {
        let Some(Ok(request)) = message.as_text().map(ClientMessage::from_json) else { continue };
        let replies: Vec<String> = match request {
            ClientMessage::Event(event) => {
                let accepted = event.verify().is_ok();
                if accepted {
                    let mut stored = events.lock().expect("events");
                    let identifier = event.tags.identifier();
                    stored.retain(|old| !(event.kind.is_addressable() && old.kind == event.kind && old.pubkey == event.pubkey && old.tags.identifier() == identifier));
                    stored.push(event.clone().into_owned());
                }
                vec![RelayMessage::ok(event.id, accepted, "").as_json()]
            }
            ClientMessage::Req { subscription_id, filters } => {
                let stored = events.lock().expect("events");
                let limit = filters.iter().map(|filter| filter.limit.unwrap_or(usize::MAX)).max().unwrap_or(0);
                let mut matching: Vec<_> = stored.iter().filter(|event| filters.iter().any(|filter| filter.match_event(event, MatchEventOptions::new()))).collect();
                matching.sort_by_key(|event| std::cmp::Reverse(event.created_at));
                let mut replies: Vec<String> = matching.into_iter().take(limit).map(|event| RelayMessage::event(subscription_id.clone().into_owned(), event.clone()).as_json()).collect();
                replies.push(RelayMessage::eose(subscription_id.into_owned()).as_json());
                replies
            }
            _ => Vec::new(),
        };
        for reply in replies {
            if socket.send(tokio_websockets::Message::text(reply)).await.is_err() {
                return;
            }
        }
    }
}

async fn serve_pkarr(mut stream: tokio::net::TcpStream, records: Arc<std::sync::Mutex<HashMap<String, Vec<u8>>>>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut request = Vec::new();
    let mut buffer = [0u8; 4096];
    let (head, mut body) = loop {
        let Ok(read) = stream.read(&mut buffer).await else { return };
        if read == 0 {
            return;
        }
        request.extend_from_slice(&buffer[..read]);
        if let Some(end) = request.windows(4).position(|window| window == b"\r\n\r\n") {
            break (String::from_utf8_lossy(&request[..end]).into_owned(), request[end + 4..].to_vec());
        }
    };
    let mut lines = head.lines();
    let mut start = lines.next().unwrap_or_default().split(' ');
    let (method, path) = (start.next().unwrap_or_default().to_owned(), start.next().unwrap_or_default().trim_start_matches('/').to_owned());
    let length = lines
        .filter_map(|line| line.split_once(':'))
        .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
        .and_then(|(_, value)| value.trim().parse::<usize>().ok())
        .unwrap_or(0);
    while body.len() < length {
        let Ok(read) = stream.read(&mut buffer).await else { return };
        if read == 0 {
            return;
        }
        body.extend_from_slice(&buffer[..read]);
    }
    let (status, reply) = match method.as_str() {
        "PUT" => {
            records.lock().expect("records").insert(path, body);
            ("204 No Content", Vec::new())
        }
        "GET" => match records.lock().expect("records").get(&path) {
            Some(found) => ("200 OK", found.clone()),
            None => ("404 Not Found", Vec::new()),
        },
        _ => ("405 Method Not Allowed", Vec::new()),
    };
    let head = format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", reply.len());
    let _ = stream.write_all(&[head.as_bytes(), &reply].concat()).await;
}

#[derive(uniffi::Enum, Clone, Copy)]
pub enum ProxyKind {
    Http,
    Socks5,
}

#[derive(uniffi::Object)]
pub struct LocalProxy {
    url: String,
    tunnels: Arc<AtomicU32>,
    frozen: Arc<tokio::sync::Notify>,
    task: tokio::task::JoinHandle<()>,
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalProxy {
    #[uniffi::constructor]
    pub async fn start(kind: ProxyKind, opening_ms: u64, refuse_every: u32) -> Result<Arc<Self>, TestnetError> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.map_err(TestnetError::new)?;
        let scheme = match kind {
            ProxyKind::Http => "http",
            ProxyKind::Socks5 => "socks5",
        };
        let url = format!("{scheme}://{}", listener.local_addr().map_err(TestnetError::new)?);
        let opening = Duration::from_millis(opening_ms);
        let tunnels = Arc::new(AtomicU32::new(0));
        let asked = Arc::new(AtomicU32::new(0));
        let counted = tunnels.clone();
        let frozen = Arc::new(tokio::sync::Notify::new());
        let freezing = frozen.clone();
        let task = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let (counted, asked, freezing) = (counted.clone(), asked.clone(), freezing.clone());
                tokio::spawn(async move {
                    let open = async |host: String, port: u16| {
                        tokio::time::sleep(opening).await;
                        let turn = asked.fetch_add(1, Ordering::Relaxed) + 1;
                        if refuse_every > 0 && turn % refuse_every == 0 {
                            return Err(io::Error::from(io::ErrorKind::ConnectionRefused));
                        }
                        connect(None, &host, port).await
                    };
                    let opened = match kind {
                        ProxyKind::Http => http_tunnel(stream, None, open).await,
                        ProxyKind::Socks5 => socks_tunnel(stream, open).await,
                    };
                    if let Ok(Some((mut client, mut server))) = opened {
                        let frozen = freezing.notified();
                        counted.fetch_add(1, Ordering::Relaxed);
                        tokio::select! {
                            _ = tokio::io::copy_bidirectional(&mut client, &mut server) => {}
                            () = frozen => std::future::pending().await,
                        }
                    }
                });
            }
        });
        Ok(Arc::new(Self { url, tunnels, frozen, task }))
    }

    pub fn url(&self) -> String {
        self.url.clone()
    }

    pub fn tunnels(&self) -> u32 {
        self.tunnels.load(Ordering::Relaxed)
    }

    pub fn freeze(&self) {
        self.frozen.notify_waiters();
    }

    pub fn stop(&self) {
        self.task.abort();
    }
}

async fn socks_tunnel(mut client: TcpStream, open: impl AsyncFnOnce(String, u16) -> io::Result<TcpStream>) -> io::Result<Option<(TcpStream, TcpStream)>> {
    let mut greeting = [0u8; 2];
    client.read_exact(&mut greeting).await?;
    let mut methods = vec![0u8; greeting[1] as usize];
    client.read_exact(&mut methods).await?;
    client.write_all(&[5, 0]).await?;
    let mut request = [0u8; 4];
    client.read_exact(&mut request).await?;
    let host = match request[3] {
        1 => {
            let mut ip = [0u8; 4];
            client.read_exact(&mut ip).await?;
            std::net::Ipv4Addr::from(ip).to_string()
        }
        3 => {
            let length = client.read_u8().await? as usize;
            let mut name = vec![0u8; length];
            client.read_exact(&mut name).await?;
            String::from_utf8_lossy(&name).into_owned()
        }
        4 => {
            let mut ip = [0u8; 16];
            client.read_exact(&mut ip).await?;
            std::net::Ipv6Addr::from(ip).to_string()
        }
        _ => return Ok(None),
    };
    let port = client.read_u16().await?;
    let Ok(server) = open(host, port).await else {
        client.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        return Ok(None);
    };
    client.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
    Ok(Some((client, server)))
}
