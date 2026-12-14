use std::{
    io,
    time::Duration,
    net::Ipv4Addr,
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
};

use data_encoding::{BASE32_NOPAD, BASE64};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};
use url::Url;

use crate::ShimError;

const MAX_HEAD: usize = 8 * 1024;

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

    pub(crate) async fn connect(&self, host: &str, port: u16) -> io::Result<Box<dyn Stream>> {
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
            return Ok(Box::new(stream));
        }
        let to = (host, port);
        let via = (proxy_host.as_str(), proxy_port);
        let stream = match self.credentials() {
            Some((user, password)) => tokio_socks::tcp::Socks5Stream::connect_with_password(via, to, &user, &password).await,
            None => tokio_socks::tcp::Socks5Stream::connect(via, to).await,
        }
        .map_err(|error| io::Error::new(io::ErrorKind::ConnectionRefused, error))?;
        Ok(Box::new(stream))
    }
}

pub(crate) async fn connect(proxy: Option<&Proxy>, host: &str, port: u16) -> io::Result<Box<dyn Stream>> {
    match proxy {
        Some(proxy) => proxy.connect(host, port).await,
        None => Ok(Box::new(TcpStream::connect((host, port)).await?)),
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
        let task = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let (upstream, expected) = (upstream.clone(), expected.clone());
                tokio::spawn(async move {
                    if let Ok(Some((mut client, mut server))) = http_tunnel(stream, Some(&upstream), Some(&expected)).await {
                        let _ = tokio::io::copy_bidirectional(&mut client, &mut server).await;
                    }
                });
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

impl Drop for ProxyBridge {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn http_tunnel(mut client: TcpStream, upstream: Option<&Proxy>, expected: Option<&str>) -> io::Result<Option<(TcpStream, Box<dyn Stream>)>> {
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
    let Ok(mut server) = connect(upstream, &host, port).await else {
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

#[derive(uniffi::Enum, Clone, Copy)]
pub enum ProxyKind {
    Http,
    Socks5,
}

#[derive(uniffi::Object)]
pub struct LocalProxy {
    url: String,
    tunnels: Arc<AtomicU32>,
    task: tokio::task::JoinHandle<()>,
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalProxy {
    #[uniffi::constructor]
    pub async fn start(kind: ProxyKind, latency_ms: u64) -> Result<Arc<Self>, ShimError> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.map_err(ShimError::failed)?;
        let scheme = match kind {
            ProxyKind::Http => "http",
            ProxyKind::Socks5 => "socks5",
        };
        let url = format!("{scheme}://{}", listener.local_addr().map_err(ShimError::failed)?);
        let latency = Duration::from_millis(latency_ms);
        let tunnels = Arc::new(AtomicU32::new(0));
        let counted = tunnels.clone();
        let task = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let counted = counted.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(latency * 2).await;
                    let opened = match kind {
                        ProxyKind::Http => http_tunnel(stream, None, None).await,
                        ProxyKind::Socks5 => socks_tunnel(stream).await,
                    };
                    if let Ok(Some((client, server))) = opened {
                        counted.fetch_add(1, Ordering::Relaxed);
                        let _ = slow_pipe(client, server, latency).await;
                    }
                });
            }
        });
        Ok(Arc::new(Self { url, tunnels, task }))
    }

    pub fn url(&self) -> String {
        self.url.clone()
    }

    pub fn tunnels(&self) -> u32 {
        self.tunnels.load(Ordering::Relaxed)
    }

    pub fn stop(&self) {
        self.task.abort();
    }
}

async fn socks_tunnel(mut client: TcpStream) -> io::Result<Option<(TcpStream, Box<dyn Stream>)>> {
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
    let Ok(server) = connect(None, &host, port).await else {
        client.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        return Ok(None);
    };
    client.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
    Ok(Some((client, server)))
}

pub(crate) async fn serve_with_latency(listener: TcpListener, to: std::net::SocketAddr, latency: Duration) {
    while let Ok((client, _)) = listener.accept().await {
        tokio::spawn(async move {
            if let Ok(server) = TcpStream::connect(to).await {
                let _ = slow_pipe(client, server, latency).await;
            }
        });
    }
}

async fn slow_pipe(client: impl Stream, server: impl Stream, latency: Duration) -> io::Result<()> {
    let (client_read, client_write) = tokio::io::split(client);
    let (server_read, server_write) = tokio::io::split(server);
    tokio::try_join!(delayed_copy(client_read, server_write, latency), delayed_copy(server_read, client_write, latency))?;
    Ok(())
}

async fn delayed_copy(mut from: impl AsyncRead + Unpin, mut to: impl AsyncWrite + Unpin, latency: Duration) -> io::Result<()> {
    let (sent, mut arriving) = tokio::sync::mpsc::unbounded_channel::<(tokio::time::Instant, Vec<u8>)>();
    let read = async move {
        let mut buffer = vec![0u8; 16 * 1024];
        loop {
            let count = from.read(&mut buffer).await?;
            if count == 0 || sent.send((tokio::time::Instant::now() + latency, buffer[..count].to_vec())).is_err() {
                return Ok::<_, io::Error>(());
            }
        }
    };
    let write = async {
        while let Some((due, bytes)) = arriving.recv().await {
            tokio::time::sleep_until(due).await;
            to.write_all(&bytes).await?;
        }
        to.shutdown().await
    };
    tokio::try_join!(read, write)?;
    Ok(())
}
