use std::sync::Arc;

use super::{BurrowDevice, BurrowDeviceList, BurrowError, BurrowIdentity, BurrowNode};
use crate::{Identity, Joining, Linking, Meeting};

#[derive(uniffi::Record)]
pub struct BurrowLinkOffer {
    pub code: String,
    pub link: String,
}

#[derive(uniffi::Object)]
pub struct BurrowJoining {
    joining: Joining,
    device: Arc<BurrowDevice>,
}

#[derive(uniffi::Object)]
pub struct BurrowMeeting {
    meeting: Meeting,
    device: Arc<BurrowDevice>,
    joined: std::sync::Mutex<Option<crate::Joined>>,
    handover: std::sync::Mutex<Option<crate::Handover>>,
}

#[derive(uniffi::Record)]
pub struct BurrowJoined {
    pub list: Arc<BurrowDeviceList>,
    pub saved: Vec<u8>,
    pub keeper: bool,
}

#[derive(uniffi::Object)]
pub struct BurrowLinking {
    linking: Linking,
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowNode {
    pub async fn offer_link(&self, device: Arc<BurrowDevice>, scheme: String) -> Result<BurrowJoiningOffer, BurrowError> {
        let (offer, joining) = self.node.offer_link().await?;
        Ok(BurrowJoiningOffer {
            offer: BurrowLinkOffer { code: offer.display_code(), link: offer.link(&scheme) },
            joining: Arc::new(BurrowJoining { joining, device }),
        })
    }

    pub fn stop_linking(&self) {
        let _runtime = self.node.enter();
        self.node.stop_linking();
    }

    pub async fn link_device(&self, code_or_link: String) -> Result<Arc<BurrowLinking>, BurrowError> {
        Ok(Arc::new(BurrowLinking { linking: self.node.link_device(&code_or_link).await? }))
    }
}

#[derive(uniffi::Record)]
pub struct BurrowJoiningOffer {
    pub offer: BurrowLinkOffer,
    pub joining: Arc<BurrowJoining>,
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowJoining {
    pub async fn meet(&self) -> Result<Arc<BurrowMeeting>, BurrowError> {
        Ok(Arc::new(BurrowMeeting {
            meeting: self.joining.meet().await?,
            device: self.device.clone(),
            joined: std::sync::Mutex::new(None),
            handover: std::sync::Mutex::new(None),
        }))
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowMeeting {
    pub fn words(&self) -> Vec<String> {
        self.meeting.words.clone()
    }

    pub async fn joined(&self, node: Arc<BurrowNode>) -> Result<BurrowJoined, BurrowError> {
        let joined = self.meeting.joined(&self.device.device.public()).await?;
        node.node.adopt(&joined).await?;
        let answer = BurrowJoined {
            list: Arc::new(BurrowDeviceList { list: joined.list.clone() }),
            saved: node.node.saved().to_bytes(),
            keeper: joined.keeper,
        };
        *self.joined.lock().expect("joined") = Some(joined);
        Ok(answer)
    }

    pub async fn done(&self) -> Result<(), BurrowError> {
        Ok(self.meeting.live().await?)
    }

    pub async fn take_keeper(&self) -> Result<Arc<BurrowIdentity>, BurrowError> {
        let joined = self.joined.lock().expect("joined").take();
        let joined = joined.ok_or_else(|| crate::Error::Refused("call joined first".into()))?;
        let handover = self.meeting.handover(&joined, &self.device.device.public()).await?;
        let identity = Identity::from_root(handover.identity.root());
        *self.handover.lock().expect("handover") = Some(handover);
        Ok(Arc::new(BurrowIdentity { identity }))
    }

    pub async fn taken(&self, node: Arc<BurrowNode>) -> Result<Vec<u8>, BurrowError> {
        let handover = self.handover.lock().expect("handover").take();
        let handover = handover.ok_or_else(|| crate::Error::Refused("call takeKeeper first".into()))?;
        self.meeting.taken(&node.node, &handover).await?;
        Ok(node.node.saved().to_bytes())
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl BurrowLinking {
    pub fn words(&self) -> Vec<String> {
        self.linking.words.clone()
    }

    pub async fn confirm(
        &self,
        node: Arc<BurrowNode>,
        identity: Arc<BurrowIdentity>,
        label: String,
        make_keeper: bool,
    ) -> Result<Arc<BurrowDeviceList>, BurrowError> {
        let list = self.linking.confirm(&node.node, &identity.identity, label, make_keeper).await?;
        Ok(Arc::new(BurrowDeviceList { list }))
    }
}
