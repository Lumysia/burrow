use std::{sync::Arc, time::Duration};

use iroh::{EndpointAddr, EndpointId};
use serde::{Deserialize, Serialize};
use subtle::ConstantTimeEq;
use tokio::sync::{Mutex, mpsc};

use crate::{
    Circle, DeviceEntry, DeviceList, DevicePublic, Error, Identity, Node, RecordKey,
    session::{Purpose, Session},
    suite::{derive, random},
};

const ALPHABET: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const CODE: usize = 10;
const WORDS: usize = 4;
const MAX_GRANT: usize = 512 * 1024;
const TOPIC: &str = "burrow device link";
const ANSWER_TIME: Duration = Duration::from_secs(30);
const TOKEN_TIME: Duration = Duration::from_secs(10);
const CONFIRM_TIME: Duration = Duration::from_secs(300);
const HANDOVER_TIME: Duration = Duration::from_secs(600);
const OFFER_TIME: Duration = Duration::from_secs(600);
const MAX_PAGES: u32 = 4096;

#[derive(Serialize, Deserialize)]
enum LinkMessage {
    Token([u8; 32]),
    Grant { list: Box<DeviceList>, finding: crate::circle::Keyed, keeper: bool, pages: u32, digest: [u8; 32] },
    Page { number: u32, page: Box<crate::circle::Page> },
    Confirmed,
    Live,
    Keeper { list: Box<DeviceList>, root: [u8; 32] },
    Taken,
    Declined,
}

fn normalize(code: &str) -> String {
    code.chars().filter(|c| c.is_ascii_alphanumeric()).map(|c| c.to_ascii_uppercase()).collect()
}

fn secret(code: &str) -> [u8; 32] {
    blake3::derive_key("burrow link code", normalize(code).as_bytes())
}

fn token(code: &str, role: &str, session: &Session) -> [u8; 32] {
    derive(session.peer().suite, &format!("link {role}"), &[&secret(code), &session.binding()])
}

fn words(session: &Session) -> Vec<String> {
    let bits = derive(session.peer().suite, "link words", &[&session.binding()]);
    let list = bip39::Language::English.word_list();
    (0..WORDS).map(|i| list[usize::from(u16::from_be_bytes([bits[2 * i], bits[2 * i + 1]]) & 0x07ff)].to_string()).collect()
}

async fn say(session: &Session, message: &LinkMessage) -> Result<(), Error> {
    let mut stream = session.open_uni().await?;
    stream.send(&postcard::to_stdvec(message).expect("encodes")).await?;
    stream.finish().await
}

async fn hear(session: &Session, time: Duration) -> Result<LinkMessage, Error> {
    let read = async {
        let bytes = session.accept_uni().await?.read_all(MAX_GRANT).await?;
        crate::strict(&bytes).ok_or_else(|| Error::Handshake("not a link message".into()))
    };
    tokio::time::timeout(time, read).await.map_err(|_| Error::Handshake("the other device did not answer".into()))?
}

fn chain_to(list: &DeviceList, mut history: Vec<DeviceList>) -> Vec<DeviceList> {
    history.retain(|l| l.person() == list.person() && l.version() < list.version());
    history.sort_by_key(DeviceList::version);
    let mut chain = Vec::new();
    let mut next = list;
    for earlier in history.iter().rev() {
        if !next.follows(earlier, crate::now()) {
            break;
        }
        chain.push(earlier.clone());
        next = earlier;
    }
    chain.reverse();
    chain
}

fn same(a: &[u8; 32], b: &[u8; 32]) -> bool {
    a.ct_eq(b).into()
}

async fn room_key(code: &str) -> Result<RecordKey, Error> {
    let code = code.to_owned();
    tokio::task::spawn_blocking(move || RecordKey::room(TOPIC, &code))
        .await
        .map_err(|_| Error::Handshake("the code could not be stretched".into()))
}

pub struct Offer {
    pub code: String,
    pub addr: EndpointAddr,
}

impl Offer {
    pub fn display_code(&self) -> String {
        format!("{}-{}", &self.code[..CODE / 2], &self.code[CODE / 2..])
    }

    pub fn link(&self, scheme: &str) -> String {
        let addr = data_encoding::BASE32_NOPAD.encode(&postcard::to_stdvec(&self.addr).expect("encodes")).to_lowercase();
        format!("{scheme}://link/{}/{addr}", self.code.to_lowercase())
    }
}

fn read_target(text: &str) -> (String, Option<EndpointAddr>) {
    if let Some((_, rest)) = text.trim().split_once("://link/")
        && let Some((code, addr)) = rest.split_once('/')
        && let Ok(bytes) = data_encoding::BASE32_NOPAD.decode(addr.to_uppercase().as_bytes())
        && let Some(addr) = crate::strict::<EndpointAddr>(&bytes)
    {
        return (normalize(code), Some(addr));
    }
    (normalize(text), None)
}

pub struct Joining {
    code: String,
    sessions: Mutex<mpsc::Receiver<Session>>,
    until: tokio::time::Instant,
}

pub struct Meeting {
    session: Session,
    pub words: Vec<String>,
}

pub struct Joined {
    pub list: DeviceList,
    pub history: Vec<DeviceList>,
    pub circle: Circle,
    pub keeper: bool,
}

pub struct Handover {
    pub list: DeviceList,
    pub identity: Identity,
}

impl Joining {
    pub async fn meet(&self) -> Result<Meeting, Error> {
        let mut sessions = self.sessions.lock().await;
        loop {
            let next = tokio::time::timeout_at(self.until, sessions.recv()).await;
            let Ok(Some(session)) = next else {
                sessions.close();
                return Err(Error::Handshake("no longer linking".into()));
            };
            let Ok(LinkMessage::Token(theirs)) = hear(&session, TOKEN_TIME).await else {
                session.close(1, b"no code");
                continue;
            };
            if !same(&theirs, &token(&self.code, "keeper", &session)) {
                session.close(1, b"wrong code");
                continue;
            }
            sessions.close();
            say(&session, &LinkMessage::Token(token(&self.code, "device", &session))).await?;
            let words = words(&session);
            return Ok(Meeting { session, words });
        }
    }
}

impl Meeting {
    pub async fn joined(&self, me: &DevicePublic) -> Result<Joined, Error> {
        say(&self.session, &LinkMessage::Confirmed).await?;
        let LinkMessage::Grant { list, finding, keeper, pages, digest } = hear(&self.session, CONFIRM_TIME).await? else {
            return Err(Error::Handshake("not a grant".into()));
        };
        let list = *list;
        list.verify().map_err(|_| Error::Handshake("a list its person did not sign".into()))?;
        let names = list.find(&me.endpoint).map(|e| &e.device) == Some(me);
        if Some(list.person()) != self.session.peer().person() || !names {
            return Err(Error::Handshake("a list that does not name this device".into()));
        }
        if pages > MAX_PAGES {
            return Err(Error::Handshake("a snapshot too large to take".into()));
        }
        let mut received = Vec::with_capacity(pages as usize);
        for expected in 0..pages {
            match hear(&self.session, ANSWER_TIME).await? {
                LinkMessage::Page { number, page } if number == expected => received.push(*page),
                _ => return Err(Error::Handshake("the snapshot pages did not come in order".into())),
            }
        }
        if crate::circle::digest(&received) != digest {
            return Err(Error::Handshake("the snapshot does not match its digest".into()));
        }
        let history: Vec<DeviceList> = received
            .iter()
            .filter_map(|page| match page {
                crate::circle::Page::Lists(lists) => Some(lists.iter().cloned()),
                _ => None,
            })
            .flatten()
            .collect();
        if let Some((first, between)) = history.split_first()
            && (first.verify().is_err() || !list.follows_through(first, between, crate::now()))
        {
            return Err(Error::Handshake("the list history does not lead to the new list".into()));
        }
        let mut circle = Circle::joining(finding);
        circle.set_own(Some(&list));
        circle.take_snapshot(received, crate::now());
        Ok(Joined { list, history, circle, keeper })
    }

    pub async fn decline(&self) -> Result<(), Error> {
        say(&self.session, &LinkMessage::Declined).await
    }

    pub async fn live(&self) -> Result<(), Error> {
        say(&self.session, &LinkMessage::Live).await
    }

    pub async fn handover(&self, joined: &Joined, me: &DevicePublic) -> Result<Handover, Error> {
        if !joined.keeper {
            return Err(Error::Handshake("the keeper role is not moving here".into()));
        }
        let LinkMessage::Keeper { list, root } = hear(&self.session, ANSWER_TIME).await? else {
            return Err(Error::Handshake("not the keeper role".into()));
        };
        let identity = Identity::from_root(&root);
        let list = *list;
        if identity.id() != joined.list.person()
            || list.verify().is_err()
            || !list.follows(&joined.list, crate::now())
            || list.keeper() != Some(me.endpoint)
        {
            return Err(Error::Handshake("a keeper role that does not name this device".into()));
        }
        Ok(Handover { list, identity })
    }

    pub async fn taken(&self, node: &Arc<Node>, handover: &Handover) -> Result<(), Error> {
        node.take_keeper(handover.list.clone()).await?;
        say(&self.session, &LinkMessage::Taken).await
    }
}

pub struct Linking {
    session: Session,
    pub words: Vec<String>,
    pub device: DevicePublic,
    slot: std::sync::Mutex<Option<tokio::sync::OwnedSemaphorePermit>>,
}

impl Linking {
    pub async fn confirm(&self, node: &Arc<Node>, identity: &Identity, label: String, keeper: bool) -> Result<DeviceList, Error> {
        let _slot = self.slot.lock().expect("slot").take();
        node.keeping()?;
        if node.own_list().is_none_or(|list| list.key() != &identity.public()) {
            return Err(Error::Handshake("not this person's identity".into()));
        }
        match hear(&self.session, CONFIRM_TIME).await {
            Ok(LinkMessage::Confirmed) => {}
            Ok(LinkMessage::Declined) => return Err(Error::Refused("the new device said the words do not match; nothing changed".into())),
            _ => return Err(Error::Handshake("the new device did not confirm the words; nothing changed".into())),
        }
        let entry = DeviceEntry { device: self.device.clone(), label, added: crate::now() };
        let mut tries = 0;
        let list = loop {
            let current = node.own_list().ok_or_else(|| Error::Handshake("this device has no list".into()))?;
            let list = current.changed(identity, |devices| {
                devices.retain(|d| d.device.endpoint != entry.device.endpoint);
                devices.push(entry.clone());
            });
            match node.set_list(list.clone()).await {
                Ok(()) => break list,
                Err(error) if tries == 3 => return Err(error),
                Err(_) => tries += 1,
            }
        };
        let circle = node.circle();
        let mut pages = circle.snapshot();
        let history = chain_to(&list, node.history());
        pages.extend(crate::messages::batches(history).into_iter().map(crate::circle::Page::Lists));
        let (finding, digest) = (*circle.finding(), crate::circle::digest(&pages));
        let count = u32::try_from(pages.len()).unwrap_or(u32::MAX);
        let mut sent =
            say(&self.session, &LinkMessage::Grant { list: Box::new(list.clone()), finding, keeper, pages: count, digest }).await;
        for (number, page) in (0..).zip(pages) {
            if sent.is_err() {
                break;
            }
            sent = say(&self.session, &LinkMessage::Page { number, page: Box::new(page) }).await;
        }
        let heard = match sent {
            Ok(()) => hear(&self.session, CONFIRM_TIME).await,
            Err(error) => Err(error),
        };
        if !matches!(heard, Ok(LinkMessage::Live)) {
            node.unlist(identity, &self.device).await;
            return Err(Error::Handshake("the new device did not take the snapshot; it was removed from the list".into()));
        }
        if !keeper {
            return Ok(list);
        }
        let named = list.handed_to(identity, self.device.endpoint);
        say(&self.session, &LinkMessage::Keeper { list: Box::new(named.clone()), root: *identity.root() }).await?;
        if !matches!(hear(&self.session, HANDOVER_TIME).await, Ok(LinkMessage::Taken)) {
            return Err(Error::Handshake(
                "the new device did not confirm it took the keeper role; this device stays the keeper unless the new one shows it is"
                    .into(),
            ));
        }
        if node.own_list().as_ref() != Some(&named)
            && let Err(error) = node.set_list(named.clone()).await
            && node.own_list().as_ref() != Some(&named)
        {
            return Err(error);
        }
        Ok(named)
    }
}

impl Node {
    pub async fn adopt(self: &Arc<Self>, joined: &Joined) -> Result<(), Error> {
        if self.own_list().is_some() {
            return Err(Error::Handshake("this device already has a list".into()));
        }
        self.set_circle(joined.circle.clone());
        let mut lists = joined.history.clone();
        lists.push(joined.list.clone());
        self.adopt_lists(joined.list.clone(), lists).await
    }

    pub async fn offer_link(&self) -> Result<(Offer, Joining), Error> {
        let code: String = random::<CODE>().iter().map(|b| ALPHABET[usize::from(b & 31)] as char).collect();
        let (sender, sessions) = mpsc::channel(4);
        self.take_links(Some(sender));
        let offer = Offer { code: code.clone(), addr: self.addr() };
        if self.has_dht() {
            self.publish_room(&room_key(&code).await?).await?;
        }
        let until = tokio::time::Instant::now() + OFFER_TIME;
        Ok((offer, Joining { code, sessions: Mutex::new(sessions), until }))
    }

    pub fn stop_linking(&self) {
        self.take_links(None);
    }

    pub async fn link_device(&self, target: &str) -> Result<Linking, Error> {
        self.keeping()?;
        let slot = self.linking_slot().ok_or_else(|| Error::Handshake("another device is being linked; finish that first".into()))?;
        let (code, addr) = read_target(target);
        let to: EndpointId = match addr {
            Some(addr) => {
                let id = addr.id;
                self.learn(addr);
                id
            }
            None => {
                let key = room_key(&code).await?;
                self.find_room(&key).await.ok_or_else(|| Error::Handshake("no device is waiting with this code".into()))?
            }
        };
        let session = self.dial(to.into(), Purpose::Link).await?;
        say(&session, &LinkMessage::Token(token(&code, "keeper", &session))).await?;
        match hear(&session, ANSWER_TIME).await? {
            LinkMessage::Token(theirs) if same(&theirs, &token(&code, "device", &session)) => {}
            _ => return Err(Error::Handshake("the device does not know the code".into())),
        }
        if session.peer().list.is_some() {
            return Err(Error::Handshake("the device already belongs to someone".into()));
        }
        let words = words(&session);
        let device = session.peer().device.clone();
        Ok(Linking { session, words, device, slot: std::sync::Mutex::new(Some(slot)) })
    }
}
