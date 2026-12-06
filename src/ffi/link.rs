use std::sync::Arc;

use super::{BurrowDevice, BurrowDeviceList, BurrowError, BurrowIdentity, BurrowNode};
use crate::{Joining, Linking, Meeting};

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
    handover: std::sync::Mutex<Option<crate::Joined>>,
}

#[derive(uniffi::Record)]
pub struct BurrowJoined {
    pub list: Arc<BurrowDeviceList>,
    pub saved: Vec<u8>,
    pub identity: Option<Arc<BurrowIdentity>>,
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
            handover: std::sync::Mutex::default(),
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
        if joined.root.is_some() {
            *self.handover.lock().expect("handover") = Some(joined.without_root());
        } else {
            node.node.adopt(&joined).await?;
        }
        Ok(BurrowJoined {
            list: Arc::new(BurrowDeviceList { list: joined.list.clone() }),
            saved: crate::Saved { list: Some(joined.list.clone()), history: joined.lists.clone(), circle: joined.circle.clone() }
                .to_bytes(),
            identity: joined.root.map(|identity| Arc::new(BurrowIdentity { identity })),
        })
    }

    pub async fn stored(&self, node: Arc<BurrowNode>) -> Result<(), BurrowError> {
        let kept = self.handover.lock().expect("handover").take();
        let Some(mut joined) = kept else {
            return Err(BurrowError::Inner(crate::Error::Handshake("no identity was handed over".into())));
        };
        if let Err(error) = self.meeting.stored(&mut joined).await {
            *self.handover.lock().expect("handover") = Some(joined);
            return Err(error.into());
        }
        node.node.adopt(&joined).await?;
        self.meeting.live().await;
        Ok(())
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
