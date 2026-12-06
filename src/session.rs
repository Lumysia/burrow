//! The handshake every connection runs before anything else (docs/design.md, "A post-quantum handshake on every
//! connection"), and the encryption of everything after it.
//!
//! The dialler opens a stream and offers its suites, with an ephemeral KEM key for each. The other side picks the best
//! suite both speak, encapsulates to the dialler's key, and proves who it is: its device keys, its person's device list,
//! what it can do, and a signature over the transcript so far, all sealed under a key from the shared secret. The
//! dialler checks the choice was the best common one, then proves itself the same way, and hears whether it was let
//! in. Both transcripts cover the
//! offers, both endpoint ids and keying material exported from QUIC's TLS session, so nobody in the middle can change
//! the suite or move the handshake to another connection. Everything after it on the connection, streams and
//! datagrams, is sealed with keys from the KEM secret and the whole transcript.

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

use crate::{
    Device, DeviceList, DevicePublic, Error, PersonId,
    suite::{self, KemPublic, KemSecret, SUITES, Tagged, aead_open, aead_seal, derive, random},
};

/// The protocol every Burrow connection speaks. What a connection is for travels inside the handshake.
pub const ALPN: &[u8] = b"burrow/1";
const PROTOCOL: u16 = 1;
const MAX_HANDSHAKE: usize = 256 * 1024;
/// The largest sealed frame on a stream.
pub const MAX_FRAME: usize = 1024 * 1024;
const HANDSHAKE_TIME: Duration = Duration::from_secs(15);
const SALT: usize = 16;

/// What a connection is for, said by the dialler.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Purpose {
    /// Messages between friends (and requests from people who want to be).
    Friends,
    /// A room's traffic.
    Room,
    /// A new device joining its person.
    Link,
}

/// What a side can do, by feature and version, so older and newer builds still talk and a missing feature degrades cleanly.
pub type Capabilities = BTreeMap<String, u16>;

pub fn capabilities() -> Capabilities {
    [("friends", 1), ("profiles", 1), ("rooms", 1), ("link", 1)].into_iter().map(|(k, v)| (k.to_string(), v)).collect()
}

/// Who is on the other end, as the handshake proved it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Peer {
    pub device: DevicePublic,
    /// Their person's device list, which names this device. None for a device that is not part of a person yet (linking).
    pub list: Option<DeviceList>,
    pub capabilities: Capabilities,
    pub purpose: Purpose,
    pub suite: u16,
}

impl Peer {
    pub fn person(&self) -> Option<PersonId> {
        self.list.as_ref().map(DeviceList::person)
    }
}

/// This side of a connection: its device and, once it belongs to a person, their device list.
#[derive(Clone)]
pub struct Local {
    pub device: Device,
    pub list: Option<DeviceList>,
}

#[derive(Serialize, Deserialize)]
struct Hello {
    protocol: u16,
    suites: Vec<u16>,
    /// An ephemeral KEM key for each offered suite, in the same order.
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
    postcard::from_bytes(bytes).map_err(|_| fail("malformed"))
}

async fn write_frame(stream: &mut SendStream, bytes: &[u8]) -> Result<(), Error> {
    stream.write_all(&(bytes.len() as u32).to_be_bytes()).await.map_err(|e| Error::Stream(e.to_string()))?;
    stream.write_all(bytes).await.map_err(|e| Error::Stream(e.to_string()))
}

/// The next frame, None when the stream ended cleanly before it.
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
    fn add(&mut self, label: &str, part: &[u8]) {
        self.hash = derive(self.suite, &format!("transcript {label}"), &[&self.hash, part]);
    }
}

fn prove(local: &Local, purpose: Purpose, transcript: &Transcript, role: &str) -> Vec<u8> {
    let body = encode(&ProofBody { device: local.device.public(), list: local.list.clone(), capabilities: capabilities(), purpose });
    let signature = local.device.sign(&format!("handshake {role}"), &[transcript.hash.as_slice(), &body].concat());
    encode(&Proof { body, signature })
}

fn check(proof: &[u8], transcript: &Transcript, role: &str, remote: EndpointId, suite: u16) -> Result<Peer, Error> {
    let proof: Proof = decode(proof)?;
    let body: ProofBody = decode(&proof.body)?;
    if body.device.endpoint != remote {
        return Err(fail("the device is not the one connected"));
    }
    if body.device.signing.suite() != suite {
        return Err(fail("the device key is not of the chosen suite"));
    }
    body.device
        .signing
        .verify(&format!("handshake {role}"), &[transcript.hash.as_slice(), &proof.body].concat(), &proof.signature)
        .map_err(|_| fail("the transcript signature does not hold"))?;
    if let Some(list) = &body.list {
        list.verify().map_err(|_| fail("the device list is not signed by its person"))?;
        if list.find(&remote).map(|entry| &entry.device) != Some(&body.device) {
            return Err(fail("the device is not on its person's list"));
        }
    }
    Ok(Peer { device: body.device, list: body.list, capabilities: body.capabilities, purpose: body.purpose, suite })
}

struct Keys {
    suite: u16,
    send: [u8; 32],
    receive: [u8; 32],
}

fn keys(secret: &[u8; 32], transcript: &Transcript, dialler: bool) -> Keys {
    let suite = transcript.suite;
    let forward = derive(suite, "dialler to listener", &[secret, &transcript.hash]);
    let backward = derive(suite, "listener to dialler", &[secret, &transcript.hash]);
    let (send, receive) = if dialler { (forward, backward) } else { (backward, forward) };
    Keys { suite, send, receive }
}

/// A connection after its handshake: who is on the other end, and sealed streams and datagrams to them.
pub struct Session {
    connection: Connection,
    peer: Peer,
    keys: Keys,
    datagrams: AtomicU64,
}

impl Session {
    /// Runs the handshake as the side that dialled.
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
        transcript.add("hello", &[hello.as_slice(), &reply.choice, &exported(&connection)?, me.as_bytes(), them.as_bytes()].concat());
        let handshake = derive(choice.suite, "handshake", &[&secret, &transcript.hash]);
        let proof = aead_open(&derive(choice.suite, "listener proof", &[&handshake]), 0, &transcript.hash, &reply.proof)
            .map_err(|_| fail("the proof does not open"))?;
        let peer = check(&proof, &transcript, "listener", them, choice.suite)?;
        transcript.add("listener", &proof);

        let mine = prove(local, purpose, &transcript, "dialler");
        write_frame(&mut send, &aead_seal(&derive(choice.suite, "dialler proof", &[&handshake]), 0, &transcript.hash, &mine)).await?;
        send.finish().map_err(|e| Error::Stream(e.to_string()))?;
        transcript.add("dialler", &mine);
        let admitted = read_frame(&mut receive, MAX_HANDSHAKE).await.ok().flatten().ok_or_else(|| fail("refused"))?;
        aead_open(&derive(choice.suite, "admitted", &[&handshake]), 0, &transcript.hash, &admitted).map_err(|_| fail("refused"))?;
        let peer = Peer { purpose, ..peer };
        Ok(Self { connection, peer, keys: keys(&handshake, &transcript, true), datagrams: AtomicU64::new(0) })
    }

    /// Runs the handshake as the side that was dialled. `admit` decides, once the dialler is known, whether to go on;
    /// the dialler hears either way.
    pub async fn accept(connection: Connection, local: &Local, admit: impl FnOnce(&Peer) -> bool) -> Result<Self, Error> {
        tokio::time::timeout(HANDSHAKE_TIME, Self::accept_inner(connection, local, admit)).await.map_err(|_| fail("timed out"))?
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
        transcript.add("hello", &[hello_bytes.as_slice(), &choice, &exported(&connection)?, them.as_bytes(), me.as_bytes()].concat());
        let handshake = derive(suite, "handshake", &[&secret, &transcript.hash]);
        let mine = prove(local, Purpose::Friends, &transcript, "listener");
        let sealed = aead_seal(&derive(suite, "listener proof", &[&handshake]), 0, &transcript.hash, &mine);
        write_frame(&mut send, &encode(&Reply { choice, proof: sealed })).await?;
        transcript.add("listener", &mine);

        let sealed = read_frame(&mut receive, MAX_HANDSHAKE).await?.ok_or_else(|| fail("no proof"))?;
        let proof = aead_open(&derive(suite, "dialler proof", &[&handshake]), 0, &transcript.hash, &sealed)
            .map_err(|_| fail("the proof does not open"))?;
        let peer = check(&proof, &transcript, "dialler", them, suite)?;
        transcript.add("dialler", &proof);
        if !admit(&peer) {
            connection.close(0u32.into(), b"refused");
            return Err(fail("refused"));
        }
        write_frame(&mut send, &aead_seal(&derive(suite, "admitted", &[&handshake]), 0, &transcript.hash, &[])).await?;
        send.finish().map_err(|e| Error::Stream(e.to_string()))?;
        Ok(Self { connection, peer, keys: keys(&handshake, &transcript, false), datagrams: AtomicU64::new(0) })
    }

    pub fn peer(&self) -> &Peer {
        &self.peer
    }

    pub fn connection(&self) -> &Connection {
        &self.connection
    }

    pub fn remote(&self) -> EndpointId {
        self.connection.remote_id()
    }

    fn sender(&self, stream: SendStream) -> Sender {
        let salt: [u8; SALT] = random();
        Sender { stream, key: derive(self.keys.suite, "stream", &[&self.keys.send, &salt]), salt: Some(salt), counter: 0 }
    }

    fn receiver(&self, stream: RecvStream) -> Receiver {
        Receiver { stream, suite: self.keys.suite, base: self.keys.receive, key: None, counter: 0, ended: false }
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

    /// The largest datagram `send_datagram` takes now, None when the other side takes none.
    pub fn max_datagram(&self) -> Option<usize> {
        self.connection.max_datagram_size().map(|size| size.saturating_sub(8 + 16))
    }

    pub fn send_datagram(&self, data: &[u8]) -> Result<(), Error> {
        let counter = self.datagrams.fetch_add(1, Ordering::Relaxed);
        let sealed = aead_seal(&self.datagram_key(&self.keys.send), counter, &[], data);
        let packet = Bytes::from([counter.to_be_bytes().as_slice(), &sealed].concat());
        self.connection.send_datagram(packet).map_err(|e| Error::Stream(e.to_string()))
    }

    /// The next datagram that opens. Ones that do not are dropped.
    pub async fn read_datagram(&self) -> Result<Vec<u8>, Error> {
        let key = self.datagram_key(&self.keys.receive);
        loop {
            let packet = self.connection.read_datagram().await?;
            let Some((counter, sealed)) = packet.split_first_chunk::<8>() else {
                continue;
            };
            if let Ok(data) = aead_open(&key, u64::from_be_bytes(*counter), &[], sealed) {
                return Ok(data);
            }
        }
    }

    pub fn close(&self, code: u32, reason: &[u8]) {
        self.connection.close(code.into(), reason);
    }
}

/// A sealed stream out. Each `send` is one frame the other side reads whole; `finish` marks the end, so a stream cut
/// short is told apart from one that ended.
pub struct Sender {
    stream: SendStream,
    key: [u8; 32],
    salt: Option<[u8; SALT]>,
    counter: u64,
}

const MORE: u8 = 0;
const END: u8 = 1;

impl Sender {
    async fn frame(&mut self, flag: u8, data: &[u8]) -> Result<(), Error> {
        if data.len() > MAX_FRAME {
            return Err(Error::Stream("a frame is too large".into()));
        }
        if let Some(salt) = self.salt.take() {
            self.stream.write_all(&salt).await.map_err(|e| Error::Stream(e.to_string()))?;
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
        self.stream.finish().map_err(|e| Error::Stream(e.to_string()))
    }
}

/// A sealed stream in.
pub struct Receiver {
    stream: RecvStream,
    suite: u16,
    base: [u8; 32],
    key: Option<[u8; 32]>,
    counter: u64,
    ended: bool,
}

impl Receiver {
    /// The next frame, None once the sender finished. An error when the stream was cut or tampered with.
    pub async fn recv(&mut self) -> Result<Option<Vec<u8>>, Error> {
        if self.ended {
            return Ok(None);
        }
        let key = match self.key {
            Some(key) => key,
            None => {
                let mut salt = [0u8; SALT];
                self.stream.read_exact(&mut salt).await.map_err(|e| Error::Stream(e.to_string()))?;
                *self.key.insert(derive(self.suite, "stream", &[&self.base, &salt]))
            }
        };
        let frame = read_frame(&mut self.stream, MAX_FRAME + 64).await?.ok_or_else(|| Error::Stream("the stream was cut".into()))?;
        let (flag, sealed) = frame.split_first().ok_or_else(|| Error::Stream("an empty frame".into()))?;
        let data = aead_open(&key, self.counter, &[*flag], sealed).map_err(|_| Error::Stream("a frame does not open".into()))?;
        self.counter += 1;
        if *flag == END {
            self.ended = true;
            return Ok(None);
        }
        Ok(Some(data))
    }

    /// Everything until the sender finished, as long as it stays under `max` bytes.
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
        Local { device, list: Some(list) }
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
                Session::accept(connection, &listener, |_| admit).await
            })
        };
        let connection = a.connect(b.addr(), ALPN).await.unwrap();
        let dialled = Session::dial(connection, &dialler, Purpose::Room).await;
        Pair { dialled, accepted: accepting.await.unwrap(), dialler, listener, _endpoints: (a, b) }
    }

    async fn talk() {
        let Pair { dialled, accepted, dialler, listener, _endpoints } = pair(true).await;
        let (dialled, accepted) = (dialled.unwrap(), accepted.unwrap());
        assert_eq!(dialled.peer().person(), listener.list.as_ref().map(DeviceList::person));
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
