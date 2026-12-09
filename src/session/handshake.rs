use super::*;

#[derive(Serialize, Deserialize)]
pub(super) struct Hello {
    pub(super) protocol: u16,
    pub(super) suites: Vec<u16>,
    pub(super) shares: Vec<Tagged>,
}

#[derive(Serialize, Deserialize)]
pub(super) struct Choice {
    pub(super) suite: u16,
    pub(super) suites: Vec<u16>,
    pub(super) ciphertext: Tagged,
}

#[derive(Serialize, Deserialize)]
pub(super) struct Reply {
    pub(super) choice: Vec<u8>,
    pub(super) proof: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
pub(super) struct ProofBody {
    pub(super) device: DevicePublic,
    pub(super) list: Option<DeviceList>,
    pub(super) capabilities: Capabilities,
    pub(super) purpose: Purpose,
    pub(super) invited: Option<[u8; 32]>,
}

#[derive(Serialize, Deserialize)]
pub(super) struct Proof {
    pub(super) body: Vec<u8>,
    pub(super) signature: Tagged,
}

pub(super) fn fail(why: &str) -> Error {
    Error::Handshake(why.into())
}

pub(super) fn encode<T: Serialize>(value: &T) -> Vec<u8> {
    postcard::to_stdvec(value).expect("encodes")
}

pub(super) fn decode<T: DeserializeOwned>(bytes: &[u8]) -> Result<T, Error> {
    crate::strict(bytes).ok_or_else(|| fail("malformed"))
}

pub(super) fn exported(connection: &Connection) -> Result<[u8; 32], Error> {
    let mut out = [0u8; 32];
    connection.export_keying_material(&mut out, b"burrow handshake", b"").map_err(|_| fail("no keying material"))?;
    Ok(out)
}

pub(super) struct Transcript {
    pub(super) suite: u16,
    pub(super) hash: [u8; 32],
}

impl Transcript {
    pub(super) fn add(&mut self, label: &str, parts: &[&[u8]]) {
        let all: Vec<&[u8]> = std::iter::once(self.hash.as_slice()).chain(parts.iter().copied()).collect();
        self.hash = derive(self.suite, &format!("transcript {label}"), &all);
    }
}

pub(super) fn invitation(ticket: &[u8; 32], transcript: &Transcript) -> [u8; 32] {
    derive(transcript.suite, "invited", &[ticket, &transcript.hash])
}

pub(super) fn prove(local: &Local, list: Option<DeviceList>, purpose: Purpose, transcript: &Transcript, role: &str) -> Vec<u8> {
    let invited = local.ticket.as_ref().map(|ticket| invitation(ticket, transcript));
    let body = encode(&ProofBody { device: local.device.public(), list, capabilities: local.capabilities.clone(), purpose, invited });
    let signature = local.device.sign(&format!("handshake {role}"), &[transcript.hash.as_slice(), &body].concat());
    encode(&Proof { body, signature })
}

pub(super) fn check(
    proof: &[u8],
    transcript: &Transcript,
    role: &str,
    remote: EndpointId,
    suite: u16,
    tickets: &[[u8; 32]],
) -> Result<Peer, Error> {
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

pub(super) fn check_list(list: &DeviceList, device: &DevicePublic) -> Result<(), Error> {
    if list.key().suite() != device.signing.suite() {
        return Err(fail("the device list is not of the chosen suite"));
    }
    list.verify().map_err(|_| fail("the device list is not signed by its person"))?;
    if list.find(&device.endpoint).map(|entry| &entry.device) != Some(device) {
        return Err(fail("the device is not on its person's list"));
    }
    Ok(())
}

pub(super) struct Keys {
    pub(super) suite: u16,
    pub(super) send: [u8; 32],
    pub(super) receive: [u8; 32],
    pub(super) binding: [u8; 32],
}

pub(super) fn keys(secret: &[u8; 32], transcript: &Transcript, dialler: bool) -> Keys {
    let suite = transcript.suite;
    let forward = derive(suite, "dialler to listener", &[secret, &transcript.hash]);
    let backward = derive(suite, "listener to dialler", &[secret, &transcript.hash]);
    let (send, receive) = if dialler { (forward, backward) } else { (backward, forward) };
    Keys { suite, send, receive, binding: derive(suite, "binding", &[secret, &transcript.hash]) }
}
