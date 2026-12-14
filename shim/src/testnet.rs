use std::{collections::HashMap, sync::Arc, time::Duration};

use iroh::{RelayConfig, RelayMap, RelayMode, RelayUrl, endpoint::presets};
use iroh_relay::server::{RelayConfig as ServerRelay, RelayUrls, Server, ServerConfig};
use rustls::crypto::{CryptoProvider, aws_lc_rs};
use tokio::sync::Mutex;

use crate::{EndpointAddress, ShimError};

#[derive(uniffi::Object)]
pub struct LocalRelay {
    url: String,
    server: Mutex<Option<Server>>,
    path: Option<tokio::task::JoinHandle<()>>,
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalRelay {
    #[uniffi::constructor]
    pub async fn start(latency_ms: u64) -> Result<Arc<Self>, ShimError> {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").map_err(ShimError::failed)?;
        let served = listener.local_addr().map_err(ShimError::failed)?;
        let (public, path) = match latency_ms {
            0 => (served, None),
            latency => {
                let front = tokio::net::TcpListener::bind("127.0.0.1:0").await.map_err(ShimError::failed)?;
                let public = front.local_addr().map_err(ShimError::failed)?;
                (public, Some(tokio::spawn(crate::proxy::serve_with_latency(front, served, Duration::from_millis(latency)))))
            }
        };
        let url = format!("http://{public}/");
        let mut relay = ServerRelay::from_http_listener(listener).map_err(ShimError::failed)?;
        relay.relay_urls = Some(RelayUrls::new([url.parse().map_err(ShimError::failed)?]).map_err(ShimError::failed)?);
        let mut config = ServerConfig::default();
        config.relay = Some(relay);
        let server = Server::spawn(config).await.map_err(ShimError::failed)?;
        Ok(Arc::new(Self { url, server: Mutex::new(Some(server)), path }))
    }

    pub fn url(&self) -> String {
        self.url.clone()
    }

    pub async fn stop(&self) {
        if let Some(path) = &self.path {
            path.abort();
        }
        if let Some(server) = self.server.lock().await.take() {
            let _ = server.shutdown().await;
        }
    }
}

#[derive(uniffi::Object)]
pub struct ClassicalPeer {
    inner: iroh::Endpoint,
    alpn: Vec<u8>,
}

#[uniffi::export(async_runtime = "tokio")]
impl ClassicalPeer {
    #[uniffi::constructor]
    pub async fn start(relay: String, alpn: Vec<u8>) -> Result<Arc<Self>, ShimError> {
        let classical = CryptoProvider { kx_groups: vec![aws_lc_rs::kx_group::X25519], ..aws_lc_rs::default_provider() };
        let url: RelayUrl = relay.parse().map_err(ShimError::invalid)?;
        let inner = iroh::Endpoint::builder(presets::Minimal)
            .crypto_provider(Arc::new(classical))
            .alpns(vec![alpn.clone()])
            .relay_mode(RelayMode::Custom(RelayMap::from_iter([RelayConfig::from(url)])))
            .clear_address_lookup()
            .bind()
            .await
            .map_err(ShimError::failed)?;
        Ok(Arc::new(Self { inner, alpn }))
    }

    pub async fn address(&self) -> EndpointAddress {
        let _ = tokio::time::timeout(PATIENCE, self.inner.online()).await;
        crate::endpoint::address(self.inner.addr())
    }

    pub async fn dial(&self, to: EndpointAddress) -> bool {
        let Ok(addr) = crate::endpoint::endpoint_addr(&to) else { return false };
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
    pub async fn start(nodes: u32) -> Result<Arc<Self>, ShimError> {
        let testnet = n0_mainline::Testnet::new(nodes as usize).await.map_err(ShimError::failed)?;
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
    task: tokio::task::JoinHandle<()>,
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalBoardServer {
    #[uniffi::constructor]
    pub async fn nostr() -> Result<Arc<Self>, ShimError> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.map_err(ShimError::failed)?;
        let url = format!("ws://{}", listener.local_addr().map_err(ShimError::failed)?);
        let events = Arc::new(std::sync::Mutex::new(Vec::<nostr::prelude::Event>::new()));
        let task = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(serve_nostr(stream, events.clone()));
            }
        });
        Ok(Arc::new(Self { url, task }))
    }

    #[uniffi::constructor]
    pub async fn pkarr() -> Result<Arc<Self>, ShimError> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.map_err(ShimError::failed)?;
        let url = format!("http://{}/", listener.local_addr().map_err(ShimError::failed)?);
        let records = Arc::new(std::sync::Mutex::new(HashMap::<String, Vec<u8>>::new()));
        let task = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(serve_pkarr(stream, records.clone()));
            }
        });
        Ok(Arc::new(Self { url, task }))
    }

    pub fn url(&self) -> String {
        self.url.clone()
    }

    pub fn stop(&self) {
        self.task.abort();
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
