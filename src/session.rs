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

pub const WIRE: u16 = 3;
pub const OLDEST_WIRE: u16 = 2;
const UNVERSIONED: u16 = 1;

pub fn capabilities() -> Capabilities {
    [("friends", 1), ("profiles", 1), ("rooms", 1), ("link", 2), ("blobs", 1), ("groups", 1), ("wire", WIRE), ("wire-oldest", OLDEST_WIRE)]
        .into_iter()
        .map(|(k, v)| (k.to_string(), v))
        .collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum Compat {
    Compatible,
    TheyNeedUpdate,
    WeNeedUpdate,
}

impl Compat {
    pub fn of(capabilities: &Capabilities) -> Self {
        let wire = capabilities.get("wire").copied().unwrap_or(UNVERSIONED);
        let oldest = capabilities.get("wire-oldest").copied().unwrap_or(wire);
        if wire < OLDEST_WIRE {
            Compat::TheyNeedUpdate
        } else if oldest > WIRE {
            Compat::WeNeedUpdate
        } else {
            Compat::Compatible
        }
    }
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

    pub fn compat(&self) -> Compat {
        Compat::of(&self.capabilities)
    }
}

#[derive(Clone)]
pub struct Local {
    pub device: Device,
    pub list: Option<DeviceList>,
    pub ticket: Option<[u8; 32]>,
    pub tickets: Vec<[u8; 32]>,
    pub capabilities: Capabilities,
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
        send.finish().map_err(|e| Error::Network(e.to_string()))?;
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
        send.finish().map_err(|e| Error::Network(e.to_string()))?;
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
        self.connection.send_datagram(packet).map_err(|e| Error::Network(e.to_string()))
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

mod handshake;
mod streams;

use handshake::*;
use streams::*;
pub use streams::{Receiver, Sender};

#[cfg(test)]
mod tests;
