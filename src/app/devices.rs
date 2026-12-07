use std::sync::Arc;

use iroh::EndpointId;

use super::{App, Ground, Setup, storage::keys};
use crate::{Circle, DeviceList, Error, Identity, Node, Saved};

#[uniffi::export(with_foreign)]
#[async_trait::async_trait]
pub trait BurrowLinkUi: Send + Sync {
    fn show_code(&self, code: String, link: String);
    async fn confirm_words(&self, words: Vec<String>) -> bool;
}

async fn join(ground: &Ground, node: &Arc<Node>, ui: &Arc<dyn BurrowLinkUi>) -> Result<Option<Identity>, Error> {
    let (offer, joining) = node.offer_link().await?;
    ui.show_code(offer.display_code(), offer.link(&ground.config.scheme));
    let meeting = joining.meet().await?;
    if !ui.confirm_words(meeting.words.clone()).await {
        let _ = meeting.decline().await;
        return Err(Error::Refused("not linked: the words did not match".into()));
    }
    let joined = meeting.joined(&ground.device.public()).await?;
    node.adopt(&joined).await?;
    ground.save_state(&node.saved()).await?;
    if let Err(error) = meeting.live().await {
        let _ = ground.store.delete(keys::STATE).await;
        return Err(Error::Refused(format!(
            "the keeper did not hear that this device is ready ({error}); it removed this device again, so link anew"
        )));
    }
    if !joined.keeper {
        return Ok(None);
    }
    let handover = meeting.handover(&joined, &ground.device.public()).await?;
    ground.keep_root(&handover.identity).await?;
    let taken = meeting.taken(node, &handover).await;
    ground.save_state(&node.saved()).await?;
    taken?;
    Ok(Some(handover.identity))
}

impl Setup {
    pub async fn link_this_device(&self, ui: Arc<dyn BurrowLinkUi>) -> Result<Arc<App>, Error> {
        let ground = self.take()?;
        let node = match Node::start(&ground.device, Saved::new(None, Circle::default()), &ground.config.settings).await {
            Ok(node) => node,
            Err(error) => {
                self.give_back(ground);
                return Err(error);
            }
        };
        let joined = join(&ground, &node, &ui).await;
        node.stop_linking();
        match joined {
            Err(error) if node.own_list().is_none() || matches!(ground.saved().await, Ok(None)) => {
                node.close().await;
                self.give_back(ground);
                Err(error)
            }
            Err(error) => {
                let burrow = App::around(ground, node).await?;
                burrow.trouble(error);
                Ok(burrow)
            }
            Ok(_) => App::around(ground, node).await,
        }
    }
}

fn endpoint(text: &str) -> Result<EndpointId, Error> {
    let text = text.trim();
    EndpointId::from_z32(text).or_else(|_| text.parse::<EndpointId>()).map_err(|_| Error::Refused(format!("not a device id: {text}")))
}

impl App {
    fn keeper(&self) -> Result<Identity, Error> {
        if self.node.removed() {
            return Err(Error::Refused("this device was removed from its person's device list".into()));
        }
        if !self.node.is_keeper() {
            return Err(Error::Refused(
                "only the keeper device can change the device list; the list names another device as keeper".into(),
            ));
        }
        self.identity().ok_or_else(|| Error::Refused("only the keeper device can change the device list; this device has no root".into()))
    }

    pub fn holds_root(&self) -> bool {
        self.identity.lock().expect("identity").is_some()
    }

    pub async fn add_device(
        &self,
        code: &str,
        label: String,
        color: Option<String>,
        as_keeper: bool,
        ui: Arc<dyn BurrowLinkUi>,
    ) -> Result<DeviceList, Error> {
        if !crate::circle::color_fits(&color) {
            return Err(Error::Refused(format!("a device color is 1 to {} bytes", crate::circle::MAX_COLOR)));
        }
        let identity = self.keeper()?;
        let before: Vec<EndpointId> =
            self.node.own_list().map(|l| l.devices().iter().map(|e| e.device.endpoint).collect()).unwrap_or_default();
        let linking = self.node.link_device(code).await?;
        if !ui.confirm_words(linking.words.clone()).await {
            return Err(Error::Refused("not linked: the words did not match".into()));
        }
        let linked = linking.confirm(&self.node, &identity, label, as_keeper).await;
        self.save_now().await?;
        let list = linked?;
        if color.is_some()
            && let Some(added) = list.devices().iter().find(|e| !before.contains(&e.device.endpoint))
        {
            self.node.color_device(added.device.endpoint, color)?;
        }
        if as_keeper {
            self.ground.store.delete(keys::ROOT).await?;
            *self.identity.lock().expect("identity") = None;
        }
        Ok(list)
    }

    async fn change_list(&self, device: &str, change: impl FnOnce(&mut Vec<crate::DeviceEntry>, EndpointId)) -> Result<DeviceList, Error> {
        let identity = self.keeper()?;
        let target = endpoint(device)?;
        let list = self.node.own_list().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        if list.find(&target).is_none() {
            return Err(Error::Refused(format!("{device} is not one of this person's devices")));
        }
        let next = list.changed(&identity, |devices| change(devices, target));
        self.node.set_list(next.clone()).await?;
        self.save_now().await?;
        Ok(next)
    }

    pub async fn remove_device(&self, device: &str) -> Result<DeviceList, Error> {
        if endpoint(device)? == self.node.id() {
            return Err(Error::Refused("this is the keeper; hand the keeper role to another device first".into()));
        }
        self.change_list(device, |devices, target| devices.retain(|e| e.device.endpoint != target)).await
    }

    pub fn set_device_color(&self, device: &str, color: Option<String>) -> Result<(), Error> {
        self.node.color_device(endpoint(device)?, color)
    }

    pub fn rename_device(&self, device: &str, label: String) -> Result<(), Error> {
        self.node.name_device(endpoint(device)?, label)
    }

    pub async fn restore_root(&self, phrase: &str) -> Result<(), Error> {
        let identity =
            Identity::from_recovery_phrase(phrase).ok_or_else(|| Error::Refused("those are not the words of a recovery phrase".into()))?;
        let list = self.node.own_list().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        if list.person() != identity.id() {
            return Err(Error::Refused("that phrase is another person's".into()));
        }
        if list.keeper() != Some(self.node.id()) {
            return Err(Error::Refused(
                "the device list names another device as keeper: link from it, or recover on a new device when none is left".into(),
            ));
        }
        self.ground.keep_root(&identity).await?;
        self.hold(identity);
        Ok(())
    }
}
