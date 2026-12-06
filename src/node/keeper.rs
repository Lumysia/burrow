use super::*;

impl Node {
    pub fn is_keeper(&self) -> bool {
        self.own_list().is_some_and(|list| list.keeper() == Some(self.id()))
    }

    pub fn removed(&self) -> bool {
        self.own_list().is_some_and(|list| list.find(&self.id()).is_none())
    }

    pub(crate) fn keeping(&self) -> Result<(), Error> {
        self.usable()?;
        match self.own_list() {
            Some(_) if self.is_keeper() => Ok(()),
            Some(_) => Err(Error::Refused("this device is not the keeper; the device list names another".into())),
            None => Err(Error::Refused("this device has no device list".into())),
        }
    }

    pub(crate) fn usable(&self) -> Result<(), Error> {
        if self.removed() {
            return Err(Error::Refused("this device was removed from its person's device list".into()));
        }
        Ok(())
    }

    pub(crate) async fn take_keeper(self: &Arc<Self>, list: DeviceList) -> Result<(), Error> {
        if list.keeper() != Some(self.id()) {
            return Err(Error::Handshake("a list that does not name this device the keeper".into()));
        }
        if self.own_list().as_ref() == Some(&list) {
            return Ok(());
        }
        self.install_list(list, Install::Follow(Vec::new())).await
    }

    pub(crate) async fn unlist(self: &Arc<Self>, identity: &Identity, device: &DevicePublic) {
        for _ in 0..3 {
            let Some(head) = self.own_list().filter(|l| l.find(&device.endpoint).is_some_and(|e| e.device == *device)) else { return };
            let without = head.changed(identity, |d| d.retain(|e| e.device != *device));
            if self.set_list(without).await.is_ok() {
                return;
            }
        }
    }
}
