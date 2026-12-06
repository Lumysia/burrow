use super::*;

impl Circle {
    pub(crate) fn on_probation(&mut self, device: Option<crate::DevicePublic>) {
        self.probation = device;
    }

    pub(crate) fn probation(&self) -> Option<crate::DevicePublic> {
        self.probation.clone()
    }
}
