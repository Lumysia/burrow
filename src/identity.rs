//! People and their devices (docs/design.md, "People and devices"). A person is an identity key, made from a 32-byte
//! root that every one of their devices holds and that a recovery phrase writes out. Each device has keys of its own,
//! listed in a device list the identity signs, so friends see one person however many devices they use.

use std::fmt;

use iroh::EndpointId;
use serde::{Deserialize, Serialize};

use crate::suite::{CryptoError, Digest, KemPublic, KemSecret, SUITE_1, SigningKey, Tagged, VerifyingKey, random};

const DEVICE_LIST: &str = "device list";
const ROLLOVER: &str = "rollover";

/// Who a person is: the hash of their identity key, with its suite. Short enough for links and DHT records, which the
/// key itself (about 2 KB) is not.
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

    /// Lower-case base32, for links and for telling people apart in an app's data.
    pub fn to_text(&self) -> String {
        data_encoding::BASE32_NOPAD.encode(&self.to_bytes()).to_lowercase()
    }

    pub fn from_text(text: &str) -> Option<Self> {
        Self::from_bytes(&data_encoding::BASE32_NOPAD.decode(text.trim().to_uppercase().as_bytes()).ok()?)
    }

    /// Twelve digits read out loud to check that the right person was added. A fingerprint, never a way to find someone:
    /// 39 bits are too few to stop someone making a key with a code they want.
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

/// A person's identity: the root every device of theirs holds, and the signing key made from it.
#[derive(Clone)]
pub struct Identity {
    root: [u8; 32],
    key: SigningKey,
}

impl Identity {
    pub fn generate() -> Self {
        Self::from_root(&random())
    }

    /// The identity a root makes. A 0.1 player's 32-byte secret becomes the root of their 0.2 identity.
    pub fn from_root(root: &[u8; 32]) -> Self {
        Self { root: *root, key: SigningKey::from_seed(SUITE_1, root).expect("suite 1 is spoken") }
    }

    pub fn root(&self) -> &[u8; 32] {
        &self.root
    }

    /// The root written as 24 English words (BIP 39), to show once and keep somewhere safe.
    pub fn recovery_phrase(&self) -> String {
        bip39::Mnemonic::from_entropy(&self.root).expect("32 bytes are valid entropy").to_string()
    }

    /// The identity a recovery phrase writes out. Case, spacing and extra whitespace do not matter, the checksum does.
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

    /// A device list naming `devices`, dated in microseconds so that the newest one wins.
    pub fn list(&self, devices: Vec<DeviceEntry>) -> DeviceList {
        self.list_after(0, devices)
    }

    fn list_after(&self, version: u64, devices: Vec<DeviceEntry>) -> DeviceList {
        let body = DeviceListBody { person: self.id(), version: crate::mailbox::now_micros().max(version + 1), devices };
        let signature = self.sign(DEVICE_LIST, &postcard::to_stdvec(&body).expect("encodes"));
        DeviceList { key: self.public(), body, signature }
    }

    /// Moves this person to `next`: a statement both keys sign, which friends follow on their own.
    pub fn roll_over(&self, next: &Identity) -> Rollover {
        let body = RolloverBody { old: self.public(), new: next.public(), at: crate::mailbox::now() };
        let message = postcard::to_stdvec(&body).expect("encodes");
        Rollover { old_signature: self.sign(ROLLOVER, &message), new_signature: next.sign(ROLLOVER, &message), body }
    }
}

/// One device's own keys: a hybrid signing key and KEM key for Burrow, and an Ed25519 key that is its address on iroh.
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

    /// The secret to keep on this device only. It never leaves it, not even to the person's other devices.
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
        let secret: DeviceSecret = postcard::from_bytes(bytes).map_err(|_| CryptoError::Malformed)?;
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

    pub(crate) fn endpoint_secret(&self) -> &iroh::SecretKey {
        &self.endpoint
    }

    pub(crate) fn sign(&self, context: &str, message: &[u8]) -> Tagged {
        self.signing.sign(context, message)
    }
}

/// What others know of a device.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DevicePublic {
    pub signing: VerifyingKey,
    pub kem: KemPublic,
    pub endpoint: EndpointId,
}

/// A device in its person's list, with the label its person gave it ("iPhone", "Mac").
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceEntry {
    pub device: DevicePublic,
    pub label: String,
    /// When it was added, in seconds since 1970.
    pub added: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct DeviceListBody {
    person: PersonId,
    version: u64,
    devices: Vec<DeviceEntry>,
}

/// The devices a person uses now, signed by their identity. A device left out of the newest list is removed: its
/// connections are refused.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceList {
    key: VerifyingKey,
    body: DeviceListBody,
    signature: Tagged,
}

impl DeviceList {
    /// The list when its signature holds and it names the person whose key signed it.
    pub fn verify(&self) -> Result<(), CryptoError> {
        if self.body.person != PersonId::of(&self.key) {
            return Err(CryptoError::Signature);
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

    /// A copy with `change` made to its devices, signed again, newer than this one whatever the clock says.
    pub fn changed(&self, identity: &Identity, change: impl FnOnce(&mut Vec<DeviceEntry>)) -> DeviceList {
        let mut devices = self.body.devices.clone();
        change(&mut devices);
        identity.list_after(self.body.version, devices)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct RolloverBody {
    old: VerifyingKey,
    new: VerifyingKey,
    at: u64,
}

/// A person moving to new identity keys, signed by both the old and the new key.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rollover {
    body: RolloverBody,
    old_signature: Tagged,
    new_signature: Tagged,
}

impl Rollover {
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

/// The link (or QR code) that adds a person as a friend: who they are, and one of their devices to reach them at.
/// `scheme` is the app's own ("myapp" gives `myapp://friend/…`).
pub fn invite(scheme: &str, person: &PersonId, device: &EndpointId) -> String {
    format!("{scheme}://friend/{}/{}", person.to_text(), device.to_z32())
}

/// The person and device an invite link names, whatever the app's scheme.
pub fn read_invite(link: &str) -> Option<(PersonId, EndpointId)> {
    let (_, rest) = link.trim().split_once("://friend/")?;
    let (person, device) = rest.split_once('/')?;
    Some((PersonId::from_text(person)?, EndpointId::from_z32(device).ok()?))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(device: &Device, label: &str) -> DeviceEntry {
        DeviceEntry { device: device.public(), label: label.into(), added: 0 }
    }

    #[test]
    fn a_recovery_phrase_gives_back_the_identity() {
        let identity = Identity::generate();
        let phrase = identity.recovery_phrase();
        assert_eq!(phrase.split(' ').count(), 24);
        let shouted = format!("  {}\n", phrase.to_uppercase().replace(' ', "   "));
        assert_eq!(Identity::from_recovery_phrase(&shouted).unwrap().id(), identity.id());
        let mut words: Vec<_> = phrase.split(' ').collect();
        words.swap(0, 1);
        if words[0] != words[1] {
            assert!(Identity::from_recovery_phrase(&words.join(" ")).is_none(), "the checksum catches a swap");
        }
    }

    #[test]
    fn a_device_keeps_its_keys() {
        let device = Device::generate();
        assert_eq!(Device::from_bytes(&device.to_bytes()).unwrap().public(), device.public());
    }

    #[test]
    fn a_device_list_is_signed_by_its_person() {
        let (identity, phone, laptop) = (Identity::generate(), Device::generate(), Device::generate());
        let list = identity.list(vec![entry(&phone, "iPhone")]);
        list.verify().unwrap();
        let both = list.changed(&identity, |d| d.push(entry(&laptop, "Mac")));
        both.verify().unwrap();
        assert!(both.version() > list.version());
        assert!(both.find(&laptop.endpoint()).is_some());

        let mut forged = both.clone();
        forged.body.devices.remove(0);
        assert!(forged.verify().is_err());
        let stranger = Identity::generate().list(vec![entry(&phone, "iPhone")]);
        let mut claimed = stranger.clone();
        claimed.body.person = identity.id();
        assert!(claimed.verify().is_err(), "a list names the person whose key signed it");
    }

    #[test]
    fn a_rollover_needs_both_keys() {
        let (old, new) = (Identity::generate(), Identity::generate());
        let rollover = old.roll_over(&new);
        rollover.verify().unwrap();
        assert_eq!((rollover.from(), rollover.to()), (old.id(), new.id()));
        let mut hijacked = rollover.clone();
        hijacked.body.new = Identity::generate().public();
        assert!(hijacked.verify().is_err());
    }

    #[test]
    fn an_invite_gives_back_the_person_and_device() {
        let (identity, device) = (Identity::generate(), Device::generate());
        let link = invite("burrow-test", &identity.id(), &device.endpoint());
        assert_eq!(read_invite(&format!(" {link}\n")), Some((identity.id(), device.endpoint())));
        assert_eq!(read_invite("burrow-test://friend/nope/nope"), None);
        assert_eq!(PersonId::from_text(&identity.id().to_text()), Some(identity.id()));
        let code = identity.id().friend_code();
        assert!(code.len() == 14 && code.split('-').all(|g| g.len() == 4 && g.bytes().all(|b| b.is_ascii_digit())), "{code}");
    }
}
