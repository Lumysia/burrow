use std::{sync::Arc, time::Duration};

use iroh::{EndpointAddr, EndpointId};
use serde::{Deserialize, Serialize};
use subtle::ConstantTimeEq;
use tokio::sync::{Mutex, mpsc};

use crate::{
    Circle, DeviceEntry, DeviceList, DevicePublic, Error, Identity, Node, RecordKey, Rollover,
    session::{Purpose, Session},
    suite::{Tagged, derive, random},
};

const ALPHABET: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const CODE: usize = 10;
const WORDS: usize = 4;
const MAX_GRANT: usize = 512 * 1024;
const TOPIC: &str = "burrow device link";
const ANSWER_TIME: Duration = Duration::from_secs(30);
const TOKEN_TIME: Duration = Duration::from_secs(10);
const CONFIRM_TIME: Duration = Duration::from_secs(300);
const OFFER_TIME: Duration = Duration::from_secs(600);

#[derive(Serialize, Deserialize)]
enum LinkMessage {
    Token([u8; 32]),
    Grant { lists: Vec<DeviceList>, circle: Vec<u8> },
    Handover { devices: Vec<DeviceEntry>, circle: Vec<u8>, at: u64 },
    Confirmed,
    Stored { list: Box<DeviceList>, accepted: Box<Tagged> },
    Moved { statement: Box<Rollover>, circle: Vec<u8> },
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
    pub lists: Vec<DeviceList>,
    pub circle: Circle,
    pub root: Option<Identity>,
    accepted: Option<Tagged>,
}

impl Joined {
    pub(crate) fn without_root(&self) -> Joined {
        Joined {
            list: self.list.clone(),
            lists: self.lists.clone(),
            circle: self.circle.clone(),
            root: None,
            accepted: self.accepted.clone(),
        }
    }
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
        let names = |list: &DeviceList| list.find(&me.endpoint).map(|e| &e.device) == Some(me);
        match hear(&self.session, CONFIRM_TIME).await? {
            LinkMessage::Grant { lists, circle } => {
                let list = lists.last().cloned().ok_or_else(|| Error::Handshake("an empty grant".into()))?;
                if lists.windows(2).any(|pair| !pair[1].follows(&pair[0], crate::now())) {
                    return Err(Error::Handshake("lists that do not form a chain".into()));
                }
                list.verify().map_err(|_| Error::Handshake("a list its person did not sign".into()))?;
                if Some(list.person()) != self.session.peer().person() || !names(&list) {
                    return Err(Error::Handshake("a list that does not name this device".into()));
                }
                let circle = Circle::from_bytes(&circle).map_err(|_| Error::Handshake("a malformed circle".into()))?;
                Ok(Joined { list, lists, circle, root: None, accepted: None })
            }
            LinkMessage::Handover { devices, circle, at } => {
                let old = self.session.peer().list.as_ref().ok_or_else(|| Error::Handshake("the keeper showed no list".into()))?;
                let next = Identity::generate();
                let list = next.list(devices);
                if !names(&list) {
                    return Err(Error::Handshake("a list that does not name this device".into()));
                }
                let circle = Circle::from_bytes(&circle).map_err(|_| Error::Handshake("a malformed circle".into()))?;
                let accepted = Some(next.accept_rollover(old.key(), at));
                Ok(Joined { list: list.clone(), lists: vec![list], circle, root: Some(next), accepted })
            }
            _ => Err(Error::Handshake("not a grant".into())),
        }
    }

    pub async fn stored(&self, joined: &mut Joined) -> Result<(), Error> {
        let accepted = joined.accepted.clone().ok_or_else(|| Error::Handshake("not a handover".into()))?;
        say(&self.session, &LinkMessage::Stored { list: Box::new(joined.list.clone()), accepted: Box::new(accepted) }).await?;
        let LinkMessage::Moved { statement, circle } = hear(&self.session, ANSWER_TIME).await? else {
            return Err(Error::Handshake("the keeper did not say it moved".into()));
        };
        let circle = Circle::from_bytes(&circle).map_err(|_| Error::Handshake("the circle does not read".into()))?;
        let old = self.session.peer().list.as_ref().ok_or_else(|| Error::Handshake("the keeper showed no list".into()))?;
        statement.follows(old, crate::now()).map_err(|_| Error::Handshake("a move the keeper's person did not sign".into()))?;
        if statement.to() != joined.list.person() || statement.new_key() != joined.list.key() {
            return Err(Error::Handshake("a move to another identity".into()));
        }
        if !circle.moving_to(&statement, &joined.list) {
            return Err(Error::Handshake("a circle without the move".into()));
        }
        joined.circle = circle;
        Ok(())
    }
}

pub struct Linking {
    session: Session,
    pub words: Vec<String>,
    pub device: DevicePublic,
}

impl Linking {
    pub async fn confirm(&self, node: &Arc<Node>, identity: &Identity, label: String, keeper: bool) -> Result<DeviceList, Error> {
        let current = node.own_list().ok_or_else(|| Error::Handshake("this device has no list".into()))?;
        if current.key() != &identity.public() {
            return Err(Error::Handshake("not this person's identity".into()));
        }
        if !matches!(hear(&self.session, CONFIRM_TIME).await?, LinkMessage::Confirmed) {
            return Err(Error::Handshake("the device did not confirm the words".into()));
        }
        let entry = DeviceEntry { device: self.device.clone(), label, added: crate::now() };
        let with_new = |current: &DeviceList| {
            let mut devices: Vec<DeviceEntry> =
                current.devices().iter().filter(|d| d.device.endpoint != entry.device.endpoint).cloned().collect();
            devices.push(entry.clone());
            devices
        };
        if !keeper {
            let mut tries = 0;
            let list = loop {
                let current = node.own_list().ok_or_else(|| Error::Handshake("this device has no list".into()))?;
                let list = current.changed(identity, |d| *d = with_new(&current));
                match node.set_list(list.clone()).await {
                    Ok(()) => break list,
                    Err(error) if tries == 3 => return Err(error),
                    Err(_) => tries += 1,
                }
            };
            let lists: Vec<DeviceList> = node.history().into_iter().filter(|l| l.version() <= list.version()).collect();
            let granted = say(&self.session, &LinkMessage::Grant { lists, circle: node.circle().for_new_device().to_bytes() }).await;
            if let Err(error) = granted {
                node.unlist(identity, &self.device).await;
                return Err(error);
            }
            return Ok(list);
        }
        let head = node.own_list().ok_or_else(|| Error::Handshake("this device has no list".into()))?;
        let devices = with_new(&head);
        let at = crate::now();
        let circle = node.circle().for_new_device().to_bytes();
        say(&self.session, &LinkMessage::Handover { devices: devices.clone(), circle, at }).await?;
        let LinkMessage::Stored { list, accepted } = hear(&self.session, CONFIRM_TIME).await? else {
            return Err(Error::Handshake("the device did not keep the new identity".into()));
        };
        if list.verify().is_err() || list.devices() != devices.as_slice() || list.version() != 1 {
            return Err(Error::Handshake("a first list other than the one handed over".into()));
        }
        let statement = identity
            .hand_over(list.key().clone(), at, *accepted)
            .map_err(|_| Error::Handshake("the device did not sign the move".into()))?;
        if let Err(error) = node.move_to(statement.clone(), (*list).clone(), head).await {
            self.session.close(1, b"the device list changed meanwhile; link again");
            return Err(error);
        }
        let circle = node.circle().for_new_device().to_bytes();
        let _ = say(&self.session, &LinkMessage::Moved { statement: Box::new(statement), circle }).await;
        Ok(*list)
    }
}

impl Node {
    pub async fn adopt(self: &Arc<Self>, joined: &Joined) -> Result<(), Error> {
        if self.own_list().is_some() {
            return Err(Error::Handshake("this device already has a list".into()));
        }
        self.set_circle(joined.circle.clone());
        self.adopt_lists(joined.list.clone(), joined.lists.clone()).await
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
        Ok(Linking { session, words, device })
    }
}
