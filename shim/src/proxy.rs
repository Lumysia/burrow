use std::{
    collections::HashMap,
    io,
    net::Ipv4Addr,
    sync::{Arc, Mutex},
    time::Duration,
};

use data_encoding::{BASE32_NOPAD, BASE64};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{Notify, mpsc},
};
use url::Url;

use crate::ShimError;

const MAX_HEAD: usize = 8 * 1024;
const RETRY_FIRST: Duration = Duration::from_millis(500);
const RETRY_LAST: Duration = Duration::from_secs(8);
const TUNNEL_PATIENCE: Duration = Duration::from_secs(20);

pub(crate) trait Stream: AsyncRead + AsyncWrite + Send + Unpin {}
impl<T: AsyncRead + AsyncWrite + Send + Unpin> Stream for T {}

#[derive(Clone, Debug)]
pub(crate) struct Proxy {
    url: Url,
}

impl Proxy {
    pub(crate) fn parse(text: &str) -> Result<Self, ShimError> {
        let url = Url::parse(text.trim()).map_err(ShimError::invalid)?;
        let known = matches!(url.scheme(), "http" | "socks5" | "socks5h");
        if !known || url.host_str().is_none_or(str::is_empty) {
            return Err(ShimError::invalid(format!("not a proxy address: {}", url.scheme())));
        }
        Ok(Self { url })
    }

    fn address(&self) -> (String, u16) {
        let host = self.url.host_str().unwrap_or_default().trim_start_matches('[').trim_end_matches(']').to_owned();
        let fallback = if self.url.scheme() == "http" { 80 } else { 1080 };
        (host, self.url.port().unwrap_or(fallback))
    }

    fn credentials(&self) -> Option<(String, String)> {
        let decode = |part: &str| percent_decode(part);
        (!self.url.username().is_empty()).then(|| (decode(self.url.username()), decode(self.url.password().unwrap_or_default())))
    }

    pub(crate) async fn open(&self, host: &str, port: u16) -> io::Result<TcpStream> {
        let (proxy_host, proxy_port) = self.address();
        if self.url.scheme() == "http" {
            let mut stream = TcpStream::connect((proxy_host.as_str(), proxy_port)).await?;
            let authority = authority(host, port);
            let mut request = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n");
            if let Some((user, password)) = self.credentials() {
                request.push_str(&format!("Proxy-Authorization: Basic {}\r\n", BASE64.encode(format!("{user}:{password}").as_bytes())));
            }
            request.push_str("\r\n");
            stream.write_all(request.as_bytes()).await?;
            let head = read_head(&mut stream).await?;
            if head.split(|byte| *byte == b' ').nth(1) != Some(b"200") {
                return Err(io::Error::new(io::ErrorKind::ConnectionRefused, "the proxy refused the connection"));
            }
            return Ok(stream);
        }
        let to = (host, port);
        let via = (proxy_host.as_str(), proxy_port);
        let stream = match self.credentials() {
            Some((user, password)) => tokio_socks::tcp::Socks5Stream::connect_with_password(via, to, &user, &password).await,
            None => tokio_socks::tcp::Socks5Stream::connect(via, to).await,
        }
        .map_err(|error| io::Error::new(io::ErrorKind::ConnectionRefused, error))?;
        Ok(stream.into_inner())
    }
}

pub(crate) async fn connect(proxy: Option<&Proxy>, host: &str, port: u16) -> io::Result<TcpStream> {
    match proxy {
        Some(proxy) => proxy.open(host, port).await,
        None => TcpStream::connect((host, port)).await,
    }
}

fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        let hex = |at: usize| bytes.get(at).and_then(|byte| (*byte as char).to_digit(16));
        match (bytes[index], hex(index + 1), hex(index + 2)) {
            (b'%', Some(high), Some(low)) => {
                out.push((high * 16 + low) as u8);
                index += 3;
            }
            (byte, _, _) => {
                out.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn authority(host: &str, port: u16) -> String {
    if host.contains(':') { format!("[{host}]:{port}") } else { format!("{host}:{port}") }
}

async fn read_head(stream: &mut (impl AsyncRead + Unpin)) -> io::Result<Vec<u8>> {
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        if head.len() >= MAX_HEAD {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "an HTTP head that is too long"));
        }
        head.push(stream.read_u8().await?);
    }
    Ok(head)
}

#[derive(uniffi::Object)]
pub struct ProxyBridge {
    url: String,
    upstream: Proxy,
    ready: Arc<Ready>,
    task: tokio::task::JoinHandle<()>,
}

#[uniffi::export(async_runtime = "tokio")]
impl ProxyBridge {
    #[uniffi::constructor]
    pub async fn start(upstream: String) -> Result<Arc<Self>, ShimError> {
        let upstream = Proxy::parse(&upstream)?;
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.map_err(ShimError::failed)?;
        let mut secret = [0u8; 16];
        getrandom::fill(&mut secret).map_err(ShimError::failed)?;
        let secret = BASE32_NOPAD.encode(&secret).to_lowercase();
        let port = listener.local_addr().map_err(ShimError::failed)?.port();
        let url = format!("http://burrow:{secret}@127.0.0.1:{port}");
        let expected: Arc<str> = format!("Basic {}", BASE64.encode(format!("burrow:{secret}").as_bytes())).into();
        let ready = Arc::new(Ready::default());
        let (served, shared) = (upstream.clone(), ready.clone());
        let task = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let (upstream, ready, expected) = (served.clone(), shared.clone(), expected.clone());
                tokio::spawn(async move {
                    let open = async |host: String, port: u16| match ready.take(&authority(&host, port)) {
                        Some(tunnel) => Ok(tunnel),
                        None => upstream.open(&host, port).await,
                    };
                    if let Ok(Some((mut client, mut server))) = http_tunnel(stream, Some(&expected), open).await {
                        let _ = tokio::io::copy_bidirectional(&mut client, &mut server).await;
                    }
                });
            }
        });
        Ok(Arc::new(Self { url, upstream, ready, task }))
    }

    pub fn url(&self) -> String {
        self.url.clone()
    }

    pub fn stop(&self) {
        self.task.abort();
    }
}

impl ProxyBridge {
    pub(crate) fn warm(&self, targets: &[(String, u16)]) -> (Warming, mpsc::UnboundedReceiver<usize>) {
        let (sent, warmed) = mpsc::unbounded_channel();
        let tasks = targets
            .iter()
            .enumerate()
            .map(|(index, (host, port))| tokio::spawn(keep_warm(index, host.clone(), *port, self.upstream.clone(), self.ready.clone(), sent.clone())))
            .collect();
        let authorities = targets.iter().map(|(host, port)| authority(host, *port)).collect();
        (Warming { tasks, authorities, ready: self.ready.clone() }, warmed)
    }
}

impl Drop for ProxyBridge {
    fn drop(&mut self) {
        self.task.abort();
    }
}

#[derive(Default)]
struct Ready {
    tunnels: Mutex<HashMap<String, TcpStream>>,
    taken: Notify,
}

impl Ready {
    fn take(&self, authority: &str) -> Option<TcpStream> {
        let tunnel = self.tunnels.lock().ok()?.remove(authority)?;
        self.taken.notify_waiters();
        let mut byte = [0u8; 1];
        matches!(tunnel.try_read(&mut byte), Err(error) if error.kind() == io::ErrorKind::WouldBlock).then_some(tunnel)
    }

    fn holds(&self, authority: &str) -> bool {
        self.tunnels.lock().is_ok_and(|tunnels| tunnels.contains_key(authority))
    }

    fn put(&self, authority: String, tunnel: TcpStream) {
        if let Ok(mut tunnels) = self.tunnels.lock() {
            tunnels.insert(authority, tunnel);
        }
    }
}

pub(crate) struct Warming {
    tasks: Vec<tokio::task::JoinHandle<()>>,
    authorities: Vec<String>,
    ready: Arc<Ready>,
}

impl Drop for Warming {
    fn drop(&mut self) {
        self.tasks.iter().for_each(tokio::task::JoinHandle::abort);
        if let Ok(mut tunnels) = self.ready.tunnels.lock() {
            self.authorities.iter().for_each(|authority| _ = tunnels.remove(authority));
        }
    }
}

async fn keep_warm(index: usize, host: String, port: u16, upstream: Proxy, ready: Arc<Ready>, warmed: mpsc::UnboundedSender<usize>) {
    let authority = authority(&host, port);
    let mut pause = RETRY_FIRST;
    loop {
        let taken = ready.taken.notified();
        tokio::pin!(taken);
        taken.as_mut().enable();
        if ready.holds(&authority) {
            taken.await;
            continue;
        }
        match tokio::time::timeout(TUNNEL_PATIENCE, upstream.open(&host, port)).await {
            Ok(Ok(tunnel)) => {
                ready.put(authority.clone(), tunnel);
                pause = RETRY_FIRST;
                if warmed.send(index).is_err() {
                    return;
                }
            }
            _ => {
                tokio::time::sleep(pause).await;
                pause = (pause * 2).min(RETRY_LAST);
            }
        }
    }
}

pub(crate) async fn http_tunnel(mut client: TcpStream, expected: Option<&str>, open: impl AsyncFnOnce(String, u16) -> io::Result<TcpStream>) -> io::Result<Option<(TcpStream, TcpStream)>> {
    let head = read_head(&mut client).await?;
    let text = String::from_utf8_lossy(&head).into_owned();
    let mut lines = text.split("\r\n");
    let mut request = lines.next().unwrap_or_default().splitn(3, ' ');
    let (method, target, version) = (request.next().unwrap_or_default(), request.next().unwrap_or_default(), request.next().unwrap_or_default());
    let headers: Vec<&str> = lines.filter(|line| !line.is_empty()).collect();
    let authorized = expected.is_none_or(|expected| {
        headers
            .iter()
            .filter_map(|line| line.split_once(':'))
            .any(|(name, value)| name.eq_ignore_ascii_case("proxy-authorization") && value.trim() == expected)
    });
    let forwarded = (method != "CONNECT").then(|| Url::parse(target).ok()).flatten().filter(|url| url.scheme() == "http");
    let (host, port) = match &forwarded {
        Some(url) => (url.host_str().unwrap_or_default().trim_start_matches('[').trim_end_matches(']').to_owned(), url.port_or_known_default().unwrap_or(80)),
        None => target
            .rsplit_once(':')
            .and_then(|(host, port)| Some((host.trim_start_matches('[').trim_end_matches(']').to_owned(), port.parse::<u16>().ok()?)))
            .unwrap_or_default(),
    };
    if !authorized || host.is_empty() || (method != "CONNECT" && forwarded.is_none()) {
        client.write_all(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n").await?;
        return Ok(None);
    }
    let Ok(mut server) = open(host, port).await else {
        client.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n").await?;
        return Ok(None);
    };
    match forwarded {
        None => client.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").await?,
        Some(url) => {
            let path = &url[url::Position::BeforePath..];
            let kept = headers.iter().filter(|line| !line.split_once(':').is_some_and(|(name, _)| name.to_ascii_lowercase().starts_with("proxy-")));
            let head = std::iter::once(format!("{method} {path} {version}")).chain(kept.map(|line| line.to_string())).collect::<Vec<_>>().join("\r\n");
            server.write_all(format!("{head}\r\n\r\n").as_bytes()).await?;
        }
    }
    Ok(Some((client, server)))
}
