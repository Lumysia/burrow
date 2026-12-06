use std::{
    collections::BTreeMap,
    sync::atomic::{AtomicU64, Ordering},
    time::Duration,
};

use bytes::Bytes;
use iroh::{
    EndpointId,
    endpoint::{Connection, RecvStream, SendStream},
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use subtle::ConstantTimeEq;

use crate::{
    Device, DeviceList, DevicePublic, Error, PersonId,
    suite::{self, KemPublic, KemSecret, SUITES, Tagged, aead_open, aead_seal, derive, random},
};

pub const ALPN: &[u8] = b"h3";
const PROTOCOL: u16 = 2;
const MAX_HANDSHAKE: usize = 256 * 1024;
pub const MAX_FRAME: usize = 1024 * 1024;
const HANDSHAKE_TIME: Duration = Duration::from_secs(15);
const DELIVERY_TIME: Duration = Duration::from_secs(10);

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Purpose {
    Friends,
    Room,
    Link,
    Blobs,
    Recover,
    Group,
}

pub type Capabilities = BTreeMap<String, u16>;

pub fn capabilities() -> Capabilities {
    [("friends", 1), ("profiles", 1), ("rooms", 1), ("link", 2), ("blobs", 1), ("groups", 1)]
        .into_iter()
        .map(|(k, v)| (k.to_string(), v))
        .collect()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Peer {
    pub device: DevicePublic,
    pub list: Option<DeviceList>,
    pub capabilities: Capabilities,
    pub purpose: Purpose,
    pub suite: u16,
    pub invited: bool,
}

impl Peer {
    pub fn person(&self) -> Option<PersonId> {
        self.list.as_ref().map(DeviceList::person)
    }
}

#[derive(Clone)]
pub struct Local {
    pub device: Device,
    pub list: Option<DeviceList>,
    pub ticket: Option<[u8; 32]>,
    pub tickets: Vec<[u8; 32]>,
}

#[derive(Serialize, Deserialize)]
struct Hello {
    protocol: u16,
    suites: Vec<u16>,
    shares: Vec<Tagged>,
}

#[derive(Serialize, Deserialize)]
struct Choice {
    suite: u16,
    suites: Vec<u16>,
    ciphertext: Tagged,
}

#[derive(Serialize, Deserialize)]
struct Reply {
    choice: Vec<u8>,
    proof: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
struct ProofBody {
    device: DevicePublic,
    list: Option<DeviceList>,
    capabilities: Capabilities,
    purpose: Purpose,
    invited: Option<[u8; 32]>,
}

#[derive(Serialize, Deserialize)]
struct Proof {
    body: Vec<u8>,
    signature: Tagged,
}

fn fail(why: &str) -> Error {
    Error::Handshake(why.into())
}

fn encode<T: Serialize>(value: &T) -> Vec<u8> {
    postcard::to_stdvec(value).expect("encodes")
}

fn decode<T: DeserializeOwned>(bytes: &[u8]) -> Result<T, Error> {
    crate::strict(bytes).ok_or_else(|| fail("malformed"))
}

async fn write_frame(stream: &mut SendStream, bytes: &[u8]) -> Result<(), Error> {
    stream.write_all(&(bytes.len() as u32).to_be_bytes()).await.map_err(|e| Error::Stream(e.to_string()))?;
    stream.write_all(bytes).await.map_err(|e| Error::Stream(e.to_string()))
}

async fn read_frame(stream: &mut RecvStream, max: usize) -> Result<Option<Vec<u8>>, Error> {
    let mut length = [0u8; 4];
    match stream.read_exact(&mut length).await {
        Ok(()) => {}
        Err(iroh::endpoint::ReadExactError::FinishedEarly(0)) => return Ok(None),
        Err(e) => return Err(Error::Stream(e.to_string())),
    }
    let length = u32::from_be_bytes(length) as usize;
    if length > max {
        return Err(Error::Stream("a frame is too large".into()));
    }
    let mut bytes = vec![0; length];
    stream.read_exact(&mut bytes).await.map_err(|e| Error::Stream(e.to_string()))?;
    Ok(Some(bytes))
}

fn exported(connection: &Connection) -> Result<[u8; 32], Error> {
    let mut out = [0u8; 32];
    connection.export_keying_material(&mut out, b"burrow handshake", b"").map_err(|_| fail("no keying material"))?;
    Ok(out)
}

struct Transcript {
    suite: u16,
    hash: [u8; 32],
}

impl Transcript {
    fn add(&mut self, label: &str, parts: &[&[u8]]) {
        let all: Vec<&[u8]> = std::iter::once(self.hash.as_slice()).chain(parts.iter().copied()).collect();
        self.hash = derive(self.suite, &format!("transcript {label}"), &all);
    }
}

fn invitation(ticket: &[u8; 32], transcript: &Transcript) -> [u8; 32] {
    derive(transcript.suite, "invited", &[ticket, &transcript.hash])
}

fn prove(local: &Local, list: Option<DeviceList>, purpose: Purpose, transcript: &Transcript, role: &str) -> Vec<u8> {
    let invited = local.ticket.as_ref().map(|ticket| invitation(ticket, transcript));
    let body = encode(&ProofBody { device: local.device.public(), list, capabilities: capabilities(), purpose, invited });
    let signature = local.device.sign(&format!("handshake {role}"), &[transcript.hash.as_slice(), &body].concat());
    encode(&Proof { body, signature })
}

fn check(proof: &[u8], transcript: &Transcript, role: &str, remote: EndpointId, suite: u16, tickets: &[[u8; 32]]) -> Result<Peer, Error> {
    let proof: Proof = decode(proof)?;
    let body: ProofBody = decode(&proof.body)?;
    if body.device.endpoint != remote {
        return Err(fail("the device is not the one connected"));
    }
    if body.device.signing.suite() != suite || body.device.kem.suite() != suite {
        return Err(fail("a device key is not of the chosen suite"));
    }
    body.device
        .signing
        .verify(&format!("handshake {role}"), &[transcript.hash.as_slice(), &proof.body].concat(), &proof.signature)
        .map_err(|_| fail("the transcript signature does not hold"))?;
    if let Some(list) = &body.list {
        check_list(list, &body.device)?;
    }
    let invited = body.invited.is_some_and(|shown| {
        let shown: &[u8] = &shown;
        tickets.iter().any(|ticket| bool::from(shown.ct_eq(&invitation(ticket, transcript)[..])))
    });
    Ok(Peer { device: body.device, list: body.list, capabilities: body.capabilities, purpose: body.purpose, suite, invited })
}

fn check_list(list: &DeviceList, device: &DevicePublic) -> Result<(), Error> {
    if list.key().suite() != device.signing.suite() {
        return Err(fail("the device list is not of the chosen suite"));
    }
    list.verify().map_err(|_| fail("the device list is not signed by its person"))?;
    if list.find(&device.endpoint).map(|entry| &entry.device) != Some(device) {
        return Err(fail("the device is not on its person's list"));
    }
    Ok(())
}

struct Keys {
    suite: u16,
    send: [u8; 32],
    receive: [u8; 32],
    binding: [u8; 32],
}

fn keys(secret: &[u8; 32], transcript: &Transcript, dialler: bool) -> Keys {
    let suite = transcript.suite;
    let forward = derive(suite, "dialler to listener", &[secret, &transcript.hash]);
    let backward = derive(suite, "listener to dialler", &[secret, &transcript.hash]);
    let (send, receive) = if dialler { (forward, backward) } else { (backward, forward) };
    Keys { suite, send, receive, binding: derive(suite, "binding", &[secret, &transcript.hash]) }
}

pub struct Session {
    connection: Connection,
    peer: Peer,
    keys: Keys,
    datagrams: AtomicU64,
    seen: std::sync::Mutex<Window>,
    told: std::sync::Mutex<Option<[u8; 32]>>,
}

const WINDOW: u64 = 128;

#[derive(Default)]
struct Window {
    top: Option<u64>,
    bits: u128,
}

impl Window {
    fn fresh(&mut self, counter: u64) -> bool {
        match self.top {
            Some(top) if counter <= top => {
                let age = top - counter;
                if age >= WINDOW || self.bits & (1 << age) != 0 {
                    return false;
                }
                self.bits |= 1 << age;
            }
            Some(top) => {
                let shift = counter - top;
                self.bits = if shift >= WINDOW { 1 } else { (self.bits << shift) | 1 };
                self.top = Some(counter);
            }
            None => {
                self.bits = 1;
                self.top = Some(counter);
            }
        }
        true
    }
}

impl Session {
    pub(crate) fn told(&self) -> Option<[u8; 32]> {
        *self.told.lock().expect("told")
    }

    pub(crate) fn set_told(&self, told: Option<[u8; 32]>) {
        *self.told.lock().expect("told") = told;
    }

    pub async fn dial(connection: Connection, local: &Local, purpose: Purpose) -> Result<Self, Error> {
        tokio::time::timeout(HANDSHAKE_TIME, Self::dial_inner(connection, local, purpose)).await.map_err(|_| fail("timed out"))?
    }

    async fn dial_inner(connection: Connection, local: &Local, purpose: Purpose) -> Result<Self, Error> {
        let (mut send, mut receive) = connection.open_bi().await?;
        let ephemeral: Vec<KemSecret> =
            SUITES.iter().map(|s| KemSecret::from_seed(*s, &random()).expect("a suite this build speaks")).collect();
        let hello = encode(&Hello {
            protocol: PROTOCOL,
            suites: SUITES.to_vec(),
            shares: ephemeral.iter().map(|k| k.public().to_tagged()).collect(),
        });
        write_frame(&mut send, &hello).await?;
        let reply: Reply = decode(&read_frame(&mut receive, MAX_HANDSHAKE).await?.ok_or_else(|| fail("no reply"))?)?;
        let choice: Choice = decode(&reply.choice)?;
        if suite::choose(&choice.suites) != Some(choice.suite) {
            return Err(fail("the other side did not pick the best common suite"));
        }
        let index = SUITES.iter().position(|s| *s == choice.suite).ok_or_else(|| fail("a suite that was not offered"))?;
        let secret = ephemeral[index].decapsulate(&choice.ciphertext).map_err(|_| fail("the encapsulation does not open"))?;

        let mut transcript = Transcript { suite: choice.suite, hash: [0; 32] };
        let (me, them) = (local.device.endpoint(), connection.remote_id());
        transcript.add("hello", &[&hello, &reply.choice, &exported(&connection)?, me.as_bytes(), them.as_bytes()]);
        let handshake = derive(choice.suite, "handshake", &[&secret, &transcript.hash]);
        let proof = aead_open(&derive(choice.suite, "listener proof", &[&handshake]), 0, &transcript.hash, &reply.proof)
            .map_err(|_| fail("the proof does not open"))?;
        let peer = check(&proof, &transcript, "listener", them, choice.suite, &[])?;
        transcript.add("listener", &[&proof]);

        let shown = if purpose == Purpose::Recover { None } else { local.list.clone() };
        let mine = prove(local, shown, purpose, &transcript, "dialler");
        write_frame(&mut send, &aead_seal(&derive(choice.suite, "dialler proof", &[&handshake]), 0, &transcript.hash, &mine)).await?;
        send.finish().map_err(|e| Error::Stream(e.to_string()))?;
        transcript.add("dialler", &[&mine]);
        let admitted = read_frame(&mut receive, MAX_HANDSHAKE)
            .await
            .ok()
            .flatten()
            .ok_or_else(|| Error::Refused("the other device did not let this one in".into()))?;
        let admitted =
            aead_open(&derive(choice.suite, "admitted", &[&handshake]), 0, &transcript.hash, &admitted).map_err(|_| fail("refused"))?;
        let list: Option<DeviceList> = decode(&admitted)?;
        if let Some(list) = &list {
            check_list(list, &peer.device)?;
        }
        transcript.add("admitted", &[&admitted]);
        if purpose == Purpose::Room && list.is_some() {
            return Err(fail("a room host shows its person only inside the room"));
        }
        let peer = Peer { purpose, list, ..peer };
        Ok(Self {
            connection,
            peer,
            keys: keys(&handshake, &transcript, true),
            datagrams: AtomicU64::new(0),
            seen: Default::default(),
            told: Default::default(),
        })
    }

    pub async fn accept(connection: Connection, local: &Local, time: Duration, admit: impl FnOnce(&Peer) -> bool) -> Result<Self, Error> {
        tokio::time::timeout(time, Self::accept_inner(connection, local, admit)).await.map_err(|_| fail("timed out"))?
    }

    async fn accept_inner(connection: Connection, local: &Local, admit: impl FnOnce(&Peer) -> bool) -> Result<Self, Error> {
        let (mut send, mut receive) = connection.accept_bi().await?;
        let hello_bytes = read_frame(&mut receive, MAX_HANDSHAKE).await?.ok_or_else(|| fail("no hello"))?;
        let hello: Hello = decode(&hello_bytes)?;
        if hello.protocol != PROTOCOL || hello.suites.len() != hello.shares.len() {
            return Err(fail("not a hello this build speaks"));
        }
        let suite = suite::choose(&hello.suites).ok_or_else(|| fail("no suite in common"))?;
        let share = &hello.shares[hello.suites.iter().position(|s| *s == suite).expect("chosen from the offers")];
        let share = KemPublic::from_tagged(share).map_err(|_| fail("a malformed KEM key"))?;
        if share.suite() != suite {
            return Err(fail("a KEM key of another suite"));
        }
        let (ciphertext, secret) = share.encapsulate();
        let choice = encode(&Choice { suite, suites: SUITES.to_vec(), ciphertext });

        let mut transcript = Transcript { suite, hash: [0; 32] };
        let (me, them) = (local.device.endpoint(), connection.remote_id());
        transcript.add("hello", &[&hello_bytes, &choice, &exported(&connection)?, them.as_bytes(), me.as_bytes()]);
        let handshake = derive(suite, "handshake", &[&secret, &transcript.hash]);
        let mine = prove(local, None, Purpose::Friends, &transcript, "listener");
        let sealed = aead_seal(&derive(suite, "listener proof", &[&handshake]), 0, &transcript.hash, &mine);
        write_frame(&mut send, &encode(&Reply { choice, proof: sealed })).await?;
        transcript.add("listener", &[&mine]);

        let sealed = read_frame(&mut receive, MAX_HANDSHAKE).await?.ok_or_else(|| fail("no proof"))?;
        let proof = aead_open(&derive(suite, "dialler proof", &[&handshake]), 0, &transcript.hash, &sealed)
            .map_err(|_| fail("the proof does not open"))?;
        let peer = check(&proof, &transcript, "dialler", them, suite, &local.tickets)?;
        transcript.add("dialler", &[&proof]);
        if !admit(&peer) {
            connection.close(0u32.into(), b"refused");
            return Err(fail("refused"));
        }
        let admitted = encode(&if peer.purpose == Purpose::Room { None } else { local.list.clone() });
        write_frame(&mut send, &aead_seal(&derive(suite, "admitted", &[&handshake]), 0, &transcript.hash, &admitted)).await?;
        send.finish().map_err(|e| Error::Stream(e.to_string()))?;
        transcript.add("admitted", &[&admitted]);
        Ok(Self {
            connection,
            peer,
            keys: keys(&handshake, &transcript, false),
            datagrams: AtomicU64::new(0),
            seen: Default::default(),
            told: Default::default(),
        })
    }

    pub fn peer(&self) -> &Peer {
        &self.peer
    }

    pub fn binding(&self) -> [u8; 32] {
        self.keys.binding
    }

    pub fn connection(&self) -> &Connection {
        &self.connection
    }

    pub fn remote(&self) -> EndpointId {
        self.connection.remote_id()
    }

    fn stream_key(&self, base: &[u8; 32], id: u64) -> [u8; 32] {
        derive(self.keys.suite, "stream", &[base, &id.to_be_bytes()])
    }

    fn sender(&self, stream: SendStream) -> Sender {
        let key = self.stream_key(&self.keys.send, stream.id().into());
        Sender { stream, key, counter: 0 }
    }

    fn receiver(&self, stream: RecvStream) -> Receiver {
        let key = self.stream_key(&self.keys.receive, stream.id().into());
        Receiver { stream, key, counter: 0, ended: false }
    }

    pub async fn open_uni(&self) -> Result<Sender, Error> {
        Ok(self.sender(self.connection.open_uni().await?))
    }

    pub async fn accept_uni(&self) -> Result<Receiver, Error> {
        Ok(self.receiver(self.connection.accept_uni().await?))
    }

    pub async fn open_bi(&self) -> Result<(Sender, Receiver), Error> {
        let (send, receive) = self.connection.open_bi().await?;
        Ok((self.sender(send), self.receiver(receive)))
    }

    pub async fn accept_bi(&self) -> Result<(Sender, Receiver), Error> {
        let (send, receive) = self.connection.accept_bi().await?;
        Ok((self.sender(send), self.receiver(receive)))
    }

    fn datagram_key(&self, base: &[u8; 32]) -> [u8; 32] {
        derive(self.keys.suite, "datagram", &[base])
    }

    pub fn max_datagram(&self) -> Option<usize> {
        self.connection.max_datagram_size().map(|size| size.saturating_sub(8 + 16))
    }

    pub fn send_datagram(&self, data: &[u8]) -> Result<(), Error> {
        let counter = self.datagrams.fetch_add(1, Ordering::Relaxed);
        let sealed = aead_seal(&self.datagram_key(&self.keys.send), counter, &[], data);
        let packet = Bytes::from([counter.to_be_bytes().as_slice(), &sealed].concat());
        self.connection.send_datagram(packet).map_err(|e| Error::Stream(e.to_string()))
    }

    pub async fn read_datagram(&self) -> Result<Vec<u8>, Error> {
        let key = self.datagram_key(&self.keys.receive);
        loop {
            let packet = self.connection.read_datagram().await?;
            let Some((counter, sealed)) = packet.split_first_chunk::<8>() else {
                continue;
            };
            let counter = u64::from_be_bytes(*counter);
            if let Ok(data) = aead_open(&key, counter, &[], sealed)
                && self.seen.lock().expect("window").fresh(counter)
            {
                return Ok(data);
            }
        }
    }

    pub fn close(&self, code: u32, reason: &[u8]) {
        self.connection.close(code.into(), reason);
    }
}

pub struct Sender {
    stream: SendStream,
    key: [u8; 32],
    counter: u64,
}

const MORE: u8 = 0;
const END: u8 = 1;

impl Sender {
    async fn frame(&mut self, flag: u8, data: &[u8]) -> Result<(), Error> {
        if data.len() > MAX_FRAME {
            return Err(Error::Stream("a frame is too large".into()));
        }
        let sealed = aead_seal(&self.key, self.counter, &[flag], data);
        self.counter += 1;
        write_frame(&mut self.stream, &[[flag].as_slice(), &sealed].concat()).await
    }

    pub async fn send(&mut self, data: &[u8]) -> Result<(), Error> {
        self.frame(MORE, data).await
    }

    pub async fn finish(mut self) -> Result<(), Error> {
        self.frame(END, &[]).await?;
        self.stream.finish().map_err(|e| Error::Stream(e.to_string()))?;
        match tokio::time::timeout(DELIVERY_TIME, self.stream.stopped()).await {
            Ok(Ok(None)) => Ok(()),
            Ok(Ok(Some(_))) => Err(Error::Stream("the other side stopped reading".into())),
            Ok(Err(e)) => Err(Error::Stream(e.to_string())),
            Err(_) => Err(Error::Stream("not delivered in time".into())),
        }
    }
}

pub struct Receiver {
    stream: RecvStream,
    key: [u8; 32],
    counter: u64,
    ended: bool,
}

impl Receiver {
    pub async fn recv(&mut self) -> Result<Option<Vec<u8>>, Error> {
        if self.ended {
            return Ok(None);
        }
        let key = self.key;
        let frame = read_frame(&mut self.stream, MAX_FRAME + 64).await?.ok_or_else(|| Error::Stream("the stream was cut".into()))?;
        let (flag, sealed) = frame.split_first().ok_or_else(|| Error::Stream("an empty frame".into()))?;
        let data = aead_open(&key, self.counter, &[*flag], sealed).map_err(|_| Error::Stream("a frame does not open".into()))?;
        self.counter += 1;
        if *flag == END {
            self.ended = true;
            self.stream.read_to_end(0).await.map_err(|e| Error::Stream(e.to_string()))?;
            return Ok(None);
        }
        Ok(Some(data))
    }

    pub async fn read_all(&mut self, max: usize) -> Result<Vec<u8>, Error> {
        let mut out = Vec::new();
        while let Some(frame) = self.recv().await? {
            if out.len() + frame.len() > max {
                return Err(Error::Stream("too much data".into()));
            }
            out.extend_from_slice(&frame);
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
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
        Local { device, list: Some(list), ticket: None, tickets: Vec::new() }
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
        assert!(matches!(dialled, Err(Error::Handshake(_))));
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
}
