use std::{
    io,
    net::{IpAddr, Ipv4Addr},
    sync::{Arc, RwLock},
};

use data_encoding::BASE64;
use subtle::ConstantTimeEq;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};
use url::Url;

use crate::Error;

const MAX_HEAD: usize = 8 * 1024;
const ENVIRONMENT: [&str; 6] = ["ALL_PROXY", "all_proxy", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Proxy {
    url: Url,
}

pub(crate) trait Stream: AsyncRead + AsyncWrite + Send + Unpin {}

impl<T: AsyncRead + AsyncWrite + Send + Unpin> Stream for T {}

impl Proxy {
    pub fn parse(text: &str) -> Result<Self, Error> {
        let url = Url::parse(text.trim()).map_err(|_| Error::Proxy(text.into()))?;
        let known = matches!(url.scheme(), "http" | "socks5" | "socks5h");
        if !known || url.host_str().is_none_or(str::is_empty) {
            return Err(Error::Proxy(text.into()));
        }
        Ok(Self { url })
    }

    pub fn system() -> Option<Self> {
        ENVIRONMENT
            .iter()
            .filter_map(|name| std::env::var(name).ok())
            .find_map(|value| Self::parse(&value).ok())
            .or_else(|| platform().and_then(|value| Self::parse(&value).ok()))
    }

    pub fn pick(text: Option<&str>) -> Result<(Route, bool), Error> {
        match text.map(str::trim) {
            None | Some("auto") => Ok((Route::system(), true)),
            Some("none") => Ok((Route::fixed(None), false)),
            Some(text) => Ok((Route::fixed(Self::choose(text)?), false)),
        }
    }

    pub fn choose(text: &str) -> Result<Option<Self>, Error> {
        if text.trim() == "system" { Ok(Self::system()) } else { Self::parse(text).map(Some) }
    }

    pub fn url(&self) -> &str {
        self.url.as_str()
    }

    fn shown(&self) -> String {
        let (host, port) = self.address();
        format!("{}://{}", self.url.scheme(), authority(&host, port))
    }

    fn address(&self) -> (String, u16) {
        let host = self.url.host_str().unwrap_or_default().trim_start_matches('[').trim_end_matches(']').to_owned();
        let fallback = if self.url.scheme() == "http" { 80 } else { 1080 };
        (host, self.url.port().unwrap_or(fallback))
    }

    fn credentials(&self) -> Option<(String, String)> {
        let decode = |part: &str| percent_encoding::percent_decode_str(part).decode_utf8_lossy().into_owned();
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
            let status = head.split(|b| *b == b' ').nth(1).unwrap_or_default();
            if status != b"200" {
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
        .map_err(|e| io::Error::new(io::ErrorKind::ConnectionRefused, e))?;
        Ok(Box::new(stream))
    }
}

type Source = Arc<dyn Fn() -> Option<Proxy> + Send + Sync>;

#[derive(Clone, Default)]
pub struct Route {
    now: Arc<RwLock<Option<Proxy>>>,
    source: Option<Source>,
    changes: Arc<tokio::sync::watch::Sender<u64>>,
}

impl Route {
    pub fn fixed(proxy: Option<Proxy>) -> Self {
        Self { now: Arc::new(RwLock::new(proxy)), ..Self::default() }
    }

    pub fn system() -> Self {
        Self::following(Proxy::system)
    }

    pub fn following(source: impl Fn() -> Option<Proxy> + Send + Sync + 'static) -> Self {
        Self { now: Arc::new(RwLock::new(source())), source: Some(Arc::new(source)), ..Self::default() }
    }

    pub fn proxy(&self) -> Option<Proxy> {
        self.now.read().expect("route").clone()
    }

    pub fn follows(&self) -> bool {
        self.source.is_some()
    }

    pub(crate) fn used(&self) -> bool {
        self.follows() || self.proxy().is_some()
    }

    pub fn refresh(&self) -> bool {
        let Some(source) = &self.source else { return false };
        let read = source();
        let mut now = self.now.write().expect("route");
        if *now == read {
            return false;
        }
        *now = read;
        self.changes.send_modify(|count| *count += 1);
        true
    }

    fn changes(&self) -> tokio::sync::watch::Receiver<u64> {
        self.changes.subscribe()
    }

    pub(crate) async fn connect(&self, host: &str, port: u16) -> io::Result<Box<dyn Stream>> {
        match self.proxy() {
            Some(proxy) => proxy.connect(host, port).await,
            None => Ok(Box::new(TcpStream::connect((host, port)).await?)),
        }
    }
}

impl std::fmt::Display for Route {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let proxy = self.proxy().map_or_else(|| "none".to_owned(), |proxy| proxy.shown());
        if self.follows() { write!(f, "system ({proxy})") } else { f.write_str(&proxy) }
    }
}

async fn reach(route: &Route, host: &str, port: u16, gate: Option<Gate>) -> io::Result<Box<dyn Stream>> {
    let Some(gate) = gate else { return route.connect(host, port).await };
    let mut last = io::Error::new(io::ErrorKind::AddrNotAvailable, "no address this device may reach");
    for addr in tokio::net::lookup_host((host, port)).await?.filter(|addr| gate(addr.ip())) {
        match route.connect(&addr.ip().to_string(), port).await {
            Ok(stream) => return Ok(stream),
            Err(error) => last = error,
        }
    }
    Err(last)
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
        let byte = stream.read_u8().await?;
        head.push(byte);
    }
    Ok(head)
}

pub(crate) type Gate = fn(IpAddr) -> bool;

pub(crate) struct Bridge {
    url: Url,
    task: tokio::task::JoinHandle<()>,
}

impl Bridge {
    pub(crate) async fn start(route: Route, gate: Option<Gate>) -> io::Result<Self> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let secret = data_encoding::BASE32_NOPAD.encode(&crate::suite::random::<16>()).to_lowercase();
        let port = listener.local_addr()?.port();
        let url = Url::parse(&format!("http://burrow:{secret}@127.0.0.1:{port}")).map_err(io::Error::other)?;
        let expected: Arc<str> = format!("Basic {}", BASE64.encode(format!("burrow:{secret}").as_bytes())).into();
        let task = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let (route, expected) = (route.clone(), expected.clone());
                tokio::spawn(async move {
                    let _ = tunnel(stream, &route, &expected, gate).await;
                });
            }
        });
        Ok(Self { url, task })
    }

    pub(crate) fn url(&self) -> &Url {
        &self.url
    }

    pub(crate) fn stop(&self) {
        self.task.abort();
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn tunnel(mut stream: TcpStream, route: &Route, expected: &str, gate: Option<Gate>) -> io::Result<()> {
    let head = read_head(&mut stream).await?;
    let head = String::from_utf8_lossy(&head);
    let mut lines = head.split("\r\n");
    let mut request = lines.next().unwrap_or_default().split(' ');
    let (method, target) = (request.next(), request.next());
    let authorized = lines.filter_map(|line| line.split_once(':')).any(|(name, value)| {
        name.trim().eq_ignore_ascii_case("proxy-authorization") && bool::from(value.trim().as_bytes().ct_eq(expected.as_bytes()))
    });
    let plain = target.and_then(|target| Url::parse(target).ok()).filter(|url| url.scheme() == "http");
    let destination = match (method, &plain) {
        (Some("CONNECT"), _) => target.and_then(|target| {
            let (host, port) = target.rsplit_once(':')?;
            Some((host.trim_start_matches('[').trim_end_matches(']').to_owned(), port.parse::<u16>().ok()?))
        }),
        (Some(_), Some(url)) => url.host_str().zip(url.port_or_known_default()).map(|(host, port)| (host.to_owned(), port)),
        _ => None,
    };
    let mut changed = route.changes();
    let (true, Some((host, port))) = (authorized, destination) else {
        stream.write_all(b"HTTP/1.1 407 Proxy Authentication Required\r\n\r\n").await?;
        return Ok(());
    };
    let mut upstream = match reach(route, host.trim_start_matches('[').trim_end_matches(']'), port, gate).await {
        Ok(upstream) => upstream,
        Err(error) => {
            stream.write_all(b"HTTP/1.1 502 Bad Gateway\r\n\r\n").await?;
            return Err(error);
        }
    };
    match plain.filter(|_| method != Some("CONNECT")) {
        Some(url) => {
            let path = &url[url::Position::BeforePath..url::Position::AfterQuery];
            let mut forwarded = format!("{} {path} HTTP/1.1\r\n", method.unwrap_or_default());
            for line in head.split("\r\n").skip(1).filter(|line| {
                let name = line.split_once(':').map(|(name, _)| name.trim().to_ascii_lowercase()).unwrap_or_default();
                !line.is_empty() && !name.starts_with("proxy-") && name != "connection"
            }) {
                forwarded.push_str(line);
                forwarded.push_str("\r\n");
            }
            forwarded.push_str("Connection: close\r\n\r\n");
            upstream.write_all(forwarded.as_bytes()).await?;
        }
        None => stream.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n").await?,
    }
    tokio::select! {
        copied = tokio::io::copy_bidirectional(&mut stream, &mut upstream) => copied.map(|_| ()),
        _ = changed.changed() => Ok(()),
    }
}

#[cfg(target_vendor = "apple")]
fn platform() -> Option<String> {
    use core_foundation::{
        base::{CFType, TCFType},
        dictionary::{CFDictionary, CFDictionaryRef},
        number::CFNumber,
        string::CFString,
    };

    #[link(name = "CFNetwork", kind = "framework")]
    unsafe extern "C" {
        fn CFNetworkCopySystemProxySettings() -> CFDictionaryRef;
    }

    let raw = unsafe { CFNetworkCopySystemProxySettings() };
    if raw.is_null() {
        return None;
    }
    let settings: CFDictionary<CFString, CFType> = unsafe { CFDictionary::wrap_under_create_rule(raw) };
    let value = |key: &'static str| settings.find(CFString::from_static_string(key)).map(|value| value.clone());
    let number = |key| value(key).and_then(|value| value.downcast::<CFNumber>()).and_then(|number| number.to_i64());
    let text = |key| value(key).and_then(|value| value.downcast::<CFString>()).map(|text| text.to_string());
    [
        ("SOCKSEnable", "SOCKSProxy", "SOCKSPort", "socks5h"),
        ("HTTPSEnable", "HTTPSProxy", "HTTPSPort", "http"),
        ("HTTPEnable", "HTTPProxy", "HTTPPort", "http"),
    ]
    .into_iter()
    .find_map(|(enable, host, port, scheme)| {
        let host = text(host).filter(|host| number(enable) == Some(1) && !host.is_empty())?;
        Some(format!("{scheme}://{}:{}", authority_host(&host), number(port)?))
    })
}

#[cfg(target_vendor = "apple")]
fn authority_host(host: &str) -> String {
    if host.contains(':') { format!("[{host}]") } else { host.to_owned() }
}

#[cfg(not(target_vendor = "apple"))]
fn platform() -> Option<String> {
    None
}

#[cfg(test)]
mod tests {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    use super::{Bridge, Proxy, Route};

    #[tokio::test]
    async fn a_bridge_tunnels_through_an_http_proxy_and_wants_its_secret() {
        let echo = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = echo.local_addr().unwrap().port();
        tokio::spawn(async move {
            let (mut stream, _) = echo.accept().await.unwrap();
            let mut buffer = [0u8; 5];
            stream.read_exact(&mut buffer).await.unwrap();
            stream.write_all(&buffer).await.unwrap();
        });
        let plain = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let plain_port = plain.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((mut stream, _)) = plain.accept().await {
                tokio::spawn(async move {
                    let head = super::read_head(&mut stream).await.unwrap();
                    let target = String::from_utf8(head).unwrap().split(' ').nth(1).unwrap().to_owned();
                    let mut upstream = tokio::net::TcpStream::connect(target).await.unwrap();
                    stream.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
                    let _ = tokio::io::copy_bidirectional(&mut stream, &mut upstream).await;
                });
            }
        });
        let bridge = Bridge::start(Route::fixed(Proxy::parse(&format!("http://127.0.0.1:{plain_port}")).ok()), None).await.unwrap();
        let gated = Bridge::start(Route::fixed(Proxy::parse(&format!("http://127.0.0.1:{plain_port}")).ok()), Some(crate::push::public))
            .await
            .unwrap();
        let through_gate = Proxy::parse(gated.url().as_str()).unwrap();
        assert!(through_gate.connect("localhost", port).await.is_err(), "a gated bridge checks the address itself");
        let mut stranger = Proxy::parse(bridge.url().as_str()).unwrap();
        stranger.url.set_password(Some("wrong")).unwrap();
        assert!(stranger.connect("127.0.0.1", port).await.is_err(), "a wrong secret is refused");
        let mut stream = Proxy::parse(bridge.url().as_str()).unwrap().connect("127.0.0.1", port).await.unwrap();
        stream.write_all(b"hello").await.unwrap();
        let mut answer = [0u8; 5];
        stream.read_exact(&mut answer).await.unwrap();
        assert_eq!(&answer, b"hello");
    }

    #[test]
    fn only_proxies_it_can_speak_parse() {
        for good in ["http://127.0.0.1:8080", "socks5://user:pass@[::1]:1080", "socks5h://proxy.example:1080", "socks5://proxy.example"] {
            assert!(Proxy::parse(good).is_ok(), "{good}");
        }
        for bad in ["https://proxy.example:443", "ftp://proxy.example", "socks4://proxy.example:1080", "proxy.example:8080", "http://:8080"]
        {
            assert!(Proxy::parse(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn a_followed_route_takes_the_systems_proxy_as_it_changes_and_shows_no_secret() {
        let system = std::sync::Arc::new(std::sync::Mutex::new(None::<Proxy>));
        let read = system.clone();
        let route = Route::following(move || read.lock().unwrap().clone());
        assert_eq!(route.to_string(), "system (none)");
        assert!(!route.refresh(), "nothing changed");
        *system.lock().unwrap() = Some(Proxy::parse("http://user:secret@127.0.0.1:1080").unwrap());
        assert!(route.refresh());
        assert_eq!(route.to_string(), "system (http://127.0.0.1:1080)");
        let fixed = Route::fixed(Some(Proxy::parse("socks5h://user:secret@proxy.example:1080").unwrap()));
        assert!(!fixed.refresh(), "a chosen proxy is kept");
        assert_eq!(fixed.to_string(), "socks5h://proxy.example:1080");
    }
}
