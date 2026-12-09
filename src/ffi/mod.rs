use std::sync::Arc;

use iroh::EndpointId;

mod app;
mod link;
mod lobby;
mod node;
mod room;
#[cfg(test)]
mod tests;

pub use app::{Burrow, BurrowConfig, BurrowOpening, BurrowSetup, BurrowSetupDone, open_burrow};
pub use lobby::{BurrowListing, BurrowLobbyChange, BurrowLobbyWatch};
pub use node::BurrowNode;
pub use room::{BurrowRoom, BurrowRoomEvent};

use crate::{Device, DeviceEntry, DeviceList, Identity, PersonId};

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum BurrowError {
    #[error("not a key: {0}")]
    Key(String),
    #[error("{0}")]
    Network(String),
    #[error("{0}")]
    TheyNeedUpdate(String),
    #[error("{0}")]
    WeNeedUpdate(String),
    #[error(transparent)]
    Inner(crate::Error),
}

impl From<crate::Error> for BurrowError {
    fn from(error: crate::Error) -> Self {
        use crate::Error::*;
        match error {
            Network(_) | Connect(_) | ConnectWithOpts(_) | Connecting(_) | Connection(_) => BurrowError::Network(error.to_string()),
            Outdated(crate::session::Compat::WeNeedUpdate) => BurrowError::WeNeedUpdate(error.to_string()),
            Outdated(_) => BurrowError::TheyNeedUpdate(error.to_string()),
            error => BurrowError::Inner(error),
        }
    }
}

#[derive(uniffi::Object)]
pub struct BurrowIdentity {
    pub(crate) identity: Identity,
}

#[uniffi::export]
impl BurrowIdentity {
    #[uniffi::constructor]
    pub fn generate() -> Arc<Self> {
        Arc::new(Self { identity: Identity::generate() })
    }

    #[uniffi::constructor]
    pub fn from_root(root: Vec<u8>) -> Result<Arc<Self>, BurrowError> {
        let root: [u8; 32] = root.try_into().map_err(|_| BurrowError::Key("a root has 32 bytes".into()))?;
        Ok(Arc::new(Self { identity: Identity::from_root(&root) }))
    }

    #[uniffi::constructor]
    pub fn from_recovery_phrase(phrase: String) -> Result<Arc<Self>, BurrowError> {
        let identity = Identity::from_recovery_phrase(&phrase).ok_or_else(|| BurrowError::Key("not a recovery phrase".into()))?;
        Ok(Arc::new(Self { identity }))
    }

    pub fn root(&self) -> Vec<u8> {
        self.identity.root().to_vec()
    }

    pub fn recovery_phrase(&self) -> String {
        self.identity.recovery_phrase()
    }

    pub fn id(&self) -> String {
        self.identity.id().to_text()
    }

    pub fn friend_code(&self) -> String {
        self.identity.id().friend_code()
    }

    pub fn first_list(&self, device: Arc<BurrowDevice>, label: String) -> Arc<BurrowDeviceList> {
        let entry = DeviceEntry { device: device.device.public(), label, added: crate::now() };
        Arc::new(BurrowDeviceList { list: self.identity.list(vec![entry]) })
    }

    pub fn recover_to(&self, fresh: Arc<BurrowIdentity>, device: Arc<BurrowDevice>, label: String) -> Vec<u8> {
        let entry = DeviceEntry { device: device.device.public(), label, added: crate::now() };
        crate::recovered(&self.identity, &fresh.identity, entry).to_bytes()
    }

    pub fn remove_device(&self, list: Arc<BurrowDeviceList>, endpoint: String) -> Result<Arc<BurrowDeviceList>, BurrowError> {
        let endpoint = self::endpoint(&endpoint)?;
        self.change(&list, |devices| devices.retain(|d| d.device.endpoint != endpoint))
    }

    pub fn rename_device(
        &self,
        list: Arc<BurrowDeviceList>,
        endpoint: String,
        label: String,
    ) -> Result<Arc<BurrowDeviceList>, BurrowError> {
        let endpoint = self::endpoint(&endpoint)?;
        self.change(&list, |devices| devices.iter_mut().filter(|d| d.device.endpoint == endpoint).for_each(|d| d.label = label.clone()))
    }
}

impl BurrowIdentity {
    fn change(&self, list: &BurrowDeviceList, change: impl FnOnce(&mut Vec<DeviceEntry>)) -> Result<Arc<BurrowDeviceList>, BurrowError> {
        if list.list.key() != &self.identity.public() {
            return Err(BurrowError::Key("a list of another person".into()));
        }
        Ok(Arc::new(BurrowDeviceList { list: list.list.changed(&self.identity, change) }))
    }
}

#[derive(uniffi::Object)]
pub struct BurrowDeviceList {
    pub(crate) list: DeviceList,
}

#[derive(uniffi::Record)]
pub struct BurrowDeviceInfo {
    pub endpoint: String,
    pub label: String,
    pub added: u64,
}

#[uniffi::export]
impl BurrowDeviceList {
    #[uniffi::constructor]
    pub fn from_bytes(bytes: Vec<u8>) -> Result<Arc<Self>, BurrowError> {
        let list: DeviceList = crate::strict(&bytes).ok_or_else(|| BurrowError::Key("not a device list".into()))?;
        list.verify().map_err(|e| BurrowError::Key(e.to_string()))?;
        Ok(Arc::new(Self { list }))
    }

    pub fn bytes(&self) -> Vec<u8> {
        postcard::to_stdvec(&self.list).expect("encodes")
    }

    pub fn keeper(&self) -> Option<String> {
        self.list.keeper().map(|endpoint| endpoint.to_z32())
    }

    pub fn person(&self) -> String {
        self.list.person().to_text()
    }

    pub fn version(&self) -> u64 {
        self.list.version()
    }

    pub fn devices(&self) -> Vec<BurrowDeviceInfo> {
        self.list
            .devices()
            .iter()
            .map(|d| BurrowDeviceInfo { endpoint: d.device.endpoint.to_z32(), label: d.label.clone(), added: d.added })
            .collect()
    }
}

#[derive(uniffi::Object)]
pub struct BurrowDevice {
    pub(crate) device: Device,
}

#[uniffi::export]
impl BurrowDevice {
    #[uniffi::constructor]
    pub fn generate() -> Arc<Self> {
        Arc::new(Self { device: Device::generate() })
    }

    #[uniffi::constructor]
    pub fn from_secret(secret: Vec<u8>) -> Result<Arc<Self>, BurrowError> {
        let device = Device::from_bytes(&secret).map_err(|e| BurrowError::Key(e.to_string()))?;
        Ok(Arc::new(Self { device }))
    }

    pub fn secret(&self) -> Vec<u8> {
        self.device.to_bytes()
    }

    pub fn endpoint(&self) -> String {
        self.device.endpoint().to_z32()
    }
}

#[derive(uniffi::Record)]
pub struct BurrowInvite {
    pub person: String,
    pub device: String,
}

#[uniffi::export]
pub fn read_invite(link: String) -> Option<BurrowInvite> {
    crate::Invite::read(&link).map(|invite| BurrowInvite { person: invite.person.to_text(), device: invite.device.to_z32() })
}

#[uniffi::export]
pub fn person_friend_code(id: String) -> Result<String, BurrowError> {
    Ok(PersonId::from_text(&id).ok_or_else(|| BurrowError::Key(id.clone()))?.friend_code())
}

#[uniffi::export]
pub fn hash_picture(bytes: Vec<u8>) -> Vec<u8> {
    crate::picture_hash(&bytes)
}

#[uniffi::export]
pub fn set_log(path: Option<String>, filter: Option<String>) -> Result<(), BurrowError> {
    Ok(crate::set_log(path, filter)?)
}

#[uniffi::export]
pub fn default_log_filter() -> String {
    crate::LOG_FILTER.into()
}

#[uniffi::export]
pub fn default_relays() -> Vec<String> {
    crate::default_relays()
}

#[uniffi::export]
pub fn default_mailbox_limits() -> crate::MailboxLimits {
    crate::MailboxLimits::default()
}

#[uniffi::export]
pub fn default_boards() -> Vec<String> {
    crate::default_boards()
}

#[uniffi::export]
pub fn default_mail_relays() -> Vec<String> {
    crate::MAIL_RELAYS.iter().map(|relay| relay.to_string()).collect()
}

#[uniffi::export]
pub fn default_pkarr_relays() -> Vec<String> {
    crate::default_pkarr_relays()
}

#[uniffi::export]
pub fn max_picture() -> u64 {
    crate::MAX_PICTURE as u64
}

pub(crate) fn endpoint(id: &str) -> Result<EndpointId, BurrowError> {
    EndpointId::from_z32(id).map_err(|_| BurrowError::Key(id.into()))
}

pub(crate) async fn stretched(topic: String, passphrase: String) -> Result<crate::RecordKey, BurrowError> {
    tokio::task::spawn_blocking(move || crate::RecordKey::room(&topic, &passphrase))
        .await
        .map_err(|_| BurrowError::Inner(crate::Error::Handshake("the passphrase could not be stretched".into())))
}
