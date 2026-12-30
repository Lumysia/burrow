use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime},
};

use futures_util::{SinkExt, StreamExt};
use n0_future::time::timeout;
use nostr::prelude::{ClientMessage, Event, EventId, Filter, RelayMessage, SubscriptionId};
use tokio::sync::{Semaphore, mpsc, oneshot};
use tokio_websockets::{ClientBuilder, Limits, Message};
use url::Url;

use crate::{
    board::WAIT,
    proxy::{self, Proxy, Stream},
    reading::Answering,
};

const IDLE: Duration = Duration::from_secs(30);
const PATIENCE: Duration = Duration::from_secs(2);
const MAX_READS: usize = 10;
const MAX_EVENTS: usize = 64;
const MAX_MESSAGE: usize = 64 << 10;

type Socket = tokio_websockets::WebSocketStream<Box<dyn Stream>>;
type Answer = Vec<RelayMessage<'static>>;

struct Request {
    key: String,
    text: String,
    reply: oneshot::Sender<Answer>,
}

struct Line {
    requests: mpsc::UnboundedSender<Request>,
    asked: Mutex<SystemTime>,
}

impl Line {
    fn open(socket: Socket) -> Arc<Self> {
        let (requests, asked) = mpsc::unbounded_channel();
        tokio::spawn(serve(socket, asked));
        Arc::new(Self { requests, asked: Mutex::new(SystemTime::now()) })
    }

    fn is_usable(&self) -> bool {
        let rested = self.asked.lock().ok().and_then(|asked| asked.elapsed().ok());
        !self.requests.is_closed() && rested.is_some_and(|rested| rested < IDLE)
    }

    async fn ask(&self, key: String, text: String) -> Option<Answer> {
        if let Ok(mut asked) = self.asked.lock() {
            *asked = SystemTime::now();
        }
        let (reply, answer) = oneshot::channel();
        self.requests.send(Request { key, text, reply }).ok()?;
        answer.await.ok()
    }
}

async fn serve(mut socket: Socket, mut requests: mpsc::UnboundedReceiver<Request>) {
    let mut waiting = HashMap::<String, (Answer, oneshot::Sender<Answer>)>::new();
    loop {
        tokio::select! {
            request = requests.recv() => {
                let Some(Request { key, text, reply }) = request else { break };
                waiting.insert(key, (Vec::new(), reply));
                if socket.send(Message::text(text)).await.is_err() { break }
            }
            message = socket.next() => {
                let Some(Ok(message)) = message else { break };
                let Some(Ok(message)) = message.as_text().map(RelayMessage::from_json) else { continue };
                let (key, ended) = match &message {
                    RelayMessage::Event { subscription_id, .. } => (subscription_id.to_string(), false),
                    RelayMessage::EndOfStoredEvents(id) | RelayMessage::Closed { subscription_id: id, .. } => (id.to_string(), true),
                    RelayMessage::Ok { event_id, .. } => (event_id.to_hex(), true),
                    _ => continue,
                };
                let stored = matches!(message, RelayMessage::EndOfStoredEvents(_));
                if let Some((answer, _)) = waiting.get_mut(&key).filter(|(answer, _)| ended || answer.len() < MAX_EVENTS) {
                    answer.push(message);
                }
                if ended && let Some((answer, reply)) = waiting.remove(&key) {
                    let _ = reply.send(answer);
                }
                if stored && socket.send(Message::text(ClientMessage::close(SubscriptionId::new(key)).as_json())).await.is_err() { break }
            }
            () = tokio::time::sleep(IDLE) => break,
        }
    }
    requests.close();
    drop(waiting);
    let _ = timeout(PATIENCE, socket.close()).await;
}

pub(crate) struct RelayLine {
    pub(crate) name: String,
    pub(crate) answering: Answering,
    url: Url,
    proxy: Option<Proxy>,
    tls: tokio_rustls::TlsConnector,
    line: tokio::sync::Mutex<Option<Arc<Line>>>,
    reads: Semaphore,
}

impl RelayLine {
    pub(crate) fn new(name: String, url: Url, proxy: Option<Proxy>, tls: tokio_rustls::TlsConnector) -> Self {
        Self { name, answering: Answering::default(), url, proxy, tls, line: tokio::sync::Mutex::new(None), reads: Semaphore::new(MAX_READS) }
    }

    pub(crate) async fn publish(&self, event: &Event) -> bool {
        let answered = self.ask(event.id.to_hex(), ClientMessage::event(event.clone()).as_json());
        matches!(timeout(WAIT, answered).await.ok().flatten().as_deref(), Some([RelayMessage::Ok { status: true, .. }]))
    }

    pub(crate) async fn query(&self, filter: &Filter) -> Option<Vec<Event>> {
        let id = SubscriptionId::generate();
        let (key, text) = (id.to_string(), ClientMessage::req(id, vec![filter.clone()]).as_json());
        let answered = async {
            let _reading = self.reads.acquire().await.ok()?;
            self.ask(key, text).await
        };
        let answer = timeout(WAIT, answered).await.ok().flatten()?;
        let complete = matches!(answer.last(), Some(RelayMessage::EndOfStoredEvents(_)));
        let events: Vec<_> = answer.into_iter().filter_map(|message| if let RelayMessage::Event { event, .. } = message { Some(event.into_owned()) } else { None }).collect();
        (complete || !events.is_empty()).then_some(events)
    }

    pub(crate) async fn round_trip(&self) -> Option<Duration> {
        let id = SubscriptionId::generate();
        let (key, text) = (id.to_string(), ClientMessage::req(id, vec![Filter::new().id(EventId::from_byte_array([0; 32]))]).as_json());
        let answered = async {
            let _reading = self.reads.acquire().await.ok()?;
            let kept = self.replacing(None).await?;
            let started = Instant::now();
            if let Ok(Some(_)) = timeout(PATIENCE, kept.ask(key.clone(), text.clone())).await {
                return Some(started.elapsed());
            }
            let fresh = self.replacing(Some(&kept)).await?;
            let started = Instant::now();
            fresh.ask(key, text).await?;
            Some(started.elapsed())
        };
        timeout(WAIT, answered).await.ok().flatten()
    }

    async fn ask(&self, key: String, text: String) -> Option<Answer> {
        let kept = self.line.lock().await.clone().filter(|line| line.is_usable());
        if let Some(line) = &kept
            && let Ok(Some(answer)) = timeout(PATIENCE, line.ask(key.clone(), text.clone())).await
        {
            return Some(answer);
        }
        self.replacing(kept.as_ref()).await?.ask(key, text).await
    }

    async fn replacing(&self, silent: Option<&Arc<Line>>) -> Option<Arc<Line>> {
        let mut line = self.line.lock().await;
        if let Some(current) = line.as_ref().filter(|current| current.is_usable() && !silent.is_some_and(|silent| Arc::ptr_eq(silent, current))) {
            return Some(current.clone());
        }
        *line = None;
        let opened = Line::open(self.connect().await?);
        *line = Some(opened.clone());
        Some(opened)
    }

    async fn connect(&self) -> Option<Socket> {
        let host = self.url.host_str()?.trim_start_matches('[').trim_end_matches(']');
        let port = self.url.port_or_known_default()?;
        let stream = proxy::connect(self.proxy.as_ref(), host, port).await.ok()?;
        let stream: Box<dyn Stream> = if self.url.scheme() == "wss" {
            let name = rustls::pki_types::ServerName::try_from(host.to_owned()).ok()?;
            Box::new(self.tls.connect(name, stream).await.ok()?)
        } else {
            Box::new(stream)
        };
        let (socket, _) = ClientBuilder::from_uri(self.url.as_str().parse().ok()?).limits(Limits::default().max_payload_len(Some(MAX_MESSAGE))).connect_on(stream).await.ok()?;
        Some(socket)
    }
}
