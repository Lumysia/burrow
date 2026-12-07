use std::fmt;

use iroh::EndpointId;
use serde::{Deserialize, Serialize};

use crate::suite::{CryptoError, Digest, KemPublic, KemSecret, SUITE_1, SigningKey, Tagged, VerifyingKey, random};

const DEVICE_LIST: &str = "device list";
const ROLLOVER: &str = "rollover";
pub const SKEW: u64 = 24 * 60 * 60;
pub const MAX_DEVICES: usize = 12;
pub const MAX_LABEL: usize = 64;

#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct PersonId(pub Digest);

impl PersonId {
    pub fn of(key: &VerifyingKey) -> Self {
        Self(Digest::of(key.suite(), "person", &key.to_tagged().bytes))
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        [self.0.suite.to_be_bytes().as_slice(), &self.0.bytes].concat()
    }

    pub fn from_bytes(bytes: &[u8]) -> Option<Self> {
        let (suite, digest) = bytes.split_first_chunk::<2>()?;
        Some(Self(Digest { suite: u16::from_be_bytes(*suite), bytes: digest.try_into().ok()? }))
    }

    pub fn to_text(&self) -> String {
        data_encoding::BASE32_NOPAD.encode(&self.to_bytes()).to_lowercase()
    }

    pub fn from_text(text: &str) -> Option<Self> {
        Self::from_bytes(&data_encoding::BASE32_NOPAD.decode(text.trim().to_uppercase().as_bytes()).ok()?)
    }

    pub fn friend_code(&self) -> String {
        let bits = u64::from_le_bytes(self.0.bytes[..8].try_into().expect("eight bytes")) >> 25;
        let digits = format!("{bits:012}");
        format!("{}-{}-{}", &digits[..4], &digits[4..8], &digits[8..])
    }
}

impl fmt::Debug for PersonId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "PersonId({})", self.to_text())
    }
}

#[derive(Clone)]
pub struct Identity {
    root: zeroize::Zeroizing<[u8; 32]>,
    key: SigningKey,
}

impl Identity {
    pub fn generate() -> Self {
        Self::from_root(&random())
    }

    pub fn from_root(root: &[u8; 32]) -> Self {
        Self { root: zeroize::Zeroizing::new(*root), key: SigningKey::from_seed(SUITE_1, root).expect("suite 1 is spoken") }
    }

    pub fn root(&self) -> &[u8; 32] {
        &self.root
    }

    pub fn recovery_secret(&self) -> RecoverySecret {
        RecoverySecret {
            signer: crate::suite::derive(SUITE_1, "recovery signer", &[self.root.as_slice()]),
            seal: crate::suite::derive(SUITE_1, "recovery seal", &[self.root.as_slice()]),
        }
    }

    pub fn recovery_key(&self) -> RecoveryKey {
        self.recovery_secret().public()
    }

    pub fn recovery_phrase(&self) -> String {
        bip39::Mnemonic::from_entropy(self.root.as_slice()).expect("32 bytes are valid entropy").to_string()
    }

    pub fn from_recovery_phrase(phrase: &str) -> Option<Self> {
        let words = phrase.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
        let entropy = bip39::Mnemonic::parse_normalized(&words).ok()?.to_entropy();
        Some(Self::from_root(&entropy.try_into().ok()?))
    }

    pub fn public(&self) -> VerifyingKey {
        self.key.public()
    }

    pub fn id(&self) -> PersonId {
        PersonId::of(&self.public())
    }

    pub(crate) fn sign(&self, context: &str, message: &[u8]) -> Tagged {
        self.key.sign(context, message)
    }

    pub fn list(&self, devices: Vec<DeviceEntry>) -> DeviceList {
        let keeper = devices.first().map(|e| e.device.endpoint);
        self.list_after(None, keeper, devices)
    }

    pub fn list_kept_by(&self, keeper: EndpointId, devices: Vec<DeviceEntry>) -> DeviceList {
        self.list_after(None, Some(keeper), devices)
    }

    fn list_after(&self, previous: Option<&DeviceList>, keeper: Option<EndpointId>, devices: Vec<DeviceEntry>) -> DeviceList {
        let body = DeviceListBody {
            person: self.id(),
            version: previous.map_or(1, |p| p.body.version.saturating_add(1)),
            previous: previous.map(DeviceList::digest),
            issued: crate::now(),
            keeper,
            devices,
        };
        let signature = self.sign(DEVICE_LIST, &postcard::to_stdvec(&body).expect("encodes"));
        DeviceList { key: self.public(), body, signature }
    }

    pub fn roll_over(&self, next: &Identity) -> Rollover {
        let at = crate::now();
        let accepted = next.accept_rollover(&self.public(), at);
        self.hand_over(next.public(), at, accepted).expect("a rollover this identity signed itself")
    }

    pub(crate) fn accept_rollover(&self, old: &VerifyingKey, at: u64) -> Tagged {
        let body = RolloverBody { old: old.clone(), new: self.public(), at };
        self.sign(ROLLOVER, &postcard::to_stdvec(&body).expect("encodes"))
    }

    pub(crate) fn hand_over(&self, new: VerifyingKey, at: u64, accepted: Tagged) -> Result<Rollover, CryptoError> {
        let body = RolloverBody { old: self.public(), new, at };
        let message = postcard::to_stdvec(&body).expect("encodes");
        let rollover = Rollover { old_signature: self.sign(ROLLOVER, &message), new_signature: accepted, body };
        rollover.verify()?;
        Ok(rollover)
    }
}

#[derive(Clone)]
pub struct Device {
    signing: SigningKey,
    kem: KemSecret,
    endpoint: iroh::SecretKey,
}

#[derive(Serialize, Deserialize)]
struct DeviceSecret {
    suite: u16,
    signing: [u8; 32],
    kem: [u8; 32],
    endpoint: [u8; 32],
}

impl Device {
    pub fn generate() -> Self {
        Self { signing: SigningKey::generate(), kem: KemSecret::generate(), endpoint: iroh::SecretKey::generate() }
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let secret = DeviceSecret {
            suite: self.signing.suite(),
            signing: *self.signing.seed(),
            kem: *self.kem.seed(),
            endpoint: self.endpoint.to_bytes(),
        };
        postcard::to_stdvec(&secret).expect("encodes")
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CryptoError> {
        let secret: DeviceSecret = crate::strict(bytes).ok_or(CryptoError::Malformed)?;
        Ok(Self {
            signing: SigningKey::from_seed(secret.suite, &secret.signing)?,
            kem: KemSecret::from_seed(secret.suite, &secret.kem)?,
            endpoint: iroh::SecretKey::from_bytes(&secret.endpoint),
        })
    }

    pub fn public(&self) -> DevicePublic {
        DevicePublic { signing: self.signing.public(), kem: self.kem.public(), endpoint: self.endpoint.public() }
    }

    pub fn endpoint(&self) -> EndpointId {
        self.endpoint.public()
    }

    pub(crate) fn decapsulate(&self, ciphertext: &Tagged) -> Result<[u8; 32], CryptoError> {
        self.kem.decapsulate(ciphertext)
    }

    pub(crate) fn endpoint_secret(&self) -> &iroh::SecretKey {
        &self.endpoint
    }

    pub(crate) fn sign(&self, context: &str, message: &[u8]) -> Tagged {
        self.signing.sign(context, message)
    }

    pub(crate) fn seeds(&self) -> (&[u8; 32], &[u8; 32]) {
        (self.kem.seed(), self.signing.seed())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DevicePublic {
    pub signing: VerifyingKey,
    pub kem: KemPublic,
    pub endpoint: EndpointId,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecoveryKey {
    pub signer: [u8; 32],
    pub seal: [u8; 32],
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecoverySecret {
    pub(crate) signer: [u8; 32],
    pub(crate) seal: [u8; 32],
}

impl RecoverySecret {
    pub fn public(&self) -> RecoveryKey {
        RecoveryKey { signer: crate::records::recovery_signer(&self.signer), seal: self.seal }
    }
}

impl Drop for RecoverySecret {
    fn drop(&mut self) {
        zeroize::Zeroize::zeroize(&mut self.signer);
        zeroize::Zeroize::zeroize(&mut self.seal);
    }
}

impl fmt::Debug for RecoverySecret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("RecoverySecret")
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceEntry {
    pub device: DevicePublic,
    pub label: String,
    pub added: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct DeviceListBody {
    person: PersonId,
    version: u64,
    previous: Option<Digest>,
    issued: u64,
    keeper: Option<EndpointId>,
    devices: Vec<DeviceEntry>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceList {
    key: VerifyingKey,
    body: DeviceListBody,
    signature: Tagged,
}

impl DeviceList {
    pub fn digest(&self) -> Digest {
        Digest::of(self.key.suite(), "device list", &postcard::to_stdvec(self).expect("encodes"))
    }

    pub fn issued(&self) -> u64 {
        self.body.issued
    }

    pub fn follows(&self, known: &DeviceList, now: u64) -> bool {
        self.body.person == known.body.person
            && known.body.version.checked_add(1) == Some(self.body.version)
            && self.body.previous == Some(known.digest())
            && self.body.issued <= now.saturating_add(SKEW)
            && self.body.issued.saturating_add(SKEW) >= known.body.issued
    }

    pub fn follows_through(&self, known: &DeviceList, between: &[DeviceList], now: u64) -> bool {
        let mut last = known;
        for list in between.iter().chain(std::iter::once(self)) {
            if list.verify().is_err() || !list.follows(last, now) {
                return false;
            }
            last = list;
        }
        true
    }

    pub fn verify(&self) -> Result<(), CryptoError> {
        if self.body.person != PersonId::of(&self.key) {
            return Err(CryptoError::Signature);
        }
        if self.body.devices.len() > MAX_DEVICES
            || self.body.devices.iter().any(|e| e.label.len() > MAX_LABEL)
            || self.body.keeper.is_none_or(|keeper| self.find(&keeper).is_none())
        {
            return Err(CryptoError::Malformed);
        }
        self.key.verify(DEVICE_LIST, &postcard::to_stdvec(&self.body).expect("encodes"), &self.signature)
    }

    pub fn person(&self) -> PersonId {
        self.body.person
    }

    pub fn key(&self) -> &VerifyingKey {
        &self.key
    }

    pub fn version(&self) -> u64 {
        self.body.version
    }

    pub fn devices(&self) -> &[DeviceEntry] {
        &self.body.devices
    }

    pub fn find(&self, endpoint: &EndpointId) -> Option<&DeviceEntry> {
        self.body.devices.iter().find(|d| d.device.endpoint == *endpoint)
    }

    pub fn keeper(&self) -> Option<EndpointId> {
        self.body.keeper
    }

    pub fn changed(&self, identity: &Identity, change: impl FnOnce(&mut Vec<DeviceEntry>)) -> DeviceList {
        let mut devices = self.body.devices.clone();
        change(&mut devices);
        identity.list_after(Some(self), self.body.keeper, devices)
    }

    pub fn handed_to(&self, identity: &Identity, keeper: EndpointId) -> DeviceList {
        identity.list_after(Some(self), Some(keeper), self.body.devices.clone())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct RolloverBody {
    old: VerifyingKey,
    new: VerifyingKey,
    at: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rollover {
    body: RolloverBody,
    old_signature: Tagged,
    new_signature: Tagged,
}

impl Rollover {
    pub fn follows(&self, known: &DeviceList, now: u64) -> Result<(), CryptoError> {
        if self.body.old != known.key || self.body.old == self.body.new {
            return Err(CryptoError::Signature);
        }
        if self.body.at > now.saturating_add(SKEW) || self.body.at.saturating_add(SKEW) < known.body.issued {
            return Err(CryptoError::Signature);
        }
        self.verify()
    }

    pub fn verify(&self) -> Result<(), CryptoError> {
        let message = postcard::to_stdvec(&self.body).expect("encodes");
        self.body.old.verify(ROLLOVER, &message, &self.old_signature)?;
        self.body.new.verify(ROLLOVER, &message, &self.new_signature)
    }

    pub fn from(&self) -> PersonId {
        PersonId::of(&self.body.old)
    }

    pub fn to(&self) -> PersonId {
        PersonId::of(&self.body.new)
    }

    pub fn new_key(&self) -> &VerifyingKey {
        &self.body.new
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Invite {
    pub person: PersonId,
    pub device: EndpointId,
    pub(crate) ticket: [u8; 32],
}

impl Invite {
    pub fn link(&self, scheme: &str) -> String {
        let ticket = data_encoding::BASE32_NOPAD.encode(&self.ticket).to_lowercase();
        format!("{scheme}://friend/{}/{}/{ticket}", self.person.to_text(), self.device.to_z32())
    }

    pub fn read(link: &str) -> Option<Self> {
        let (_, rest) = link.trim().split_once("://friend/")?;
        let mut parts = rest.split('/');
        let person = PersonId::from_text(parts.next()?)?;
        let device = EndpointId::from_z32(parts.next()?).ok()?;
        let ticket = data_encoding::BASE32_NOPAD.decode(parts.next()?.to_uppercase().as_bytes()).ok()?.try_into().ok()?;
        parts.next().is_none().then_some(Self { person, device, ticket })
    }
}

#[cfg(test)]
mod tests;
