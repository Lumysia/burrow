use serde::{Deserialize, Serialize};

use super::{Circle, Stamp};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Named {
    pub(super) name: String,
    pub(super) stamp: Stamp,
}

impl Circle {
    pub(crate) fn device_name(&self, device: &iroh::EndpointId) -> Option<&str> {
        self.names.get(device).map(|n| n.name.as_str())
    }

    pub(crate) fn name_device(&mut self, device: iroh::EndpointId, name: String, now: u64) -> bool {
        let before = self.names.get(&device);
        if before.is_some_and(|n| n.name == name) {
            return false;
        }
        let stamp = Stamp::after(now, before.map(|n| n.stamp));
        self.names.insert(device, Named { name, stamp });
        self.revision += 1;
        true
    }

    pub(crate) fn names(&self) -> Vec<(iroh::EndpointId, Named)> {
        self.names.iter().map(|(d, n)| (*d, n.clone())).collect()
    }

    pub(crate) fn merge_names(&mut self, offered: Vec<(iroh::EndpointId, Named)>, now: u64) -> bool {
        let mut changed = false;
        for (device, named) in offered {
            let fits = named.name.len() <= crate::identity::MAX_LABEL && named.stamp.at <= now.saturating_add(crate::identity::SKEW);
            if !fits || self.names.get(&device).is_some_and(|n| n.stamp >= named.stamp) {
                continue;
            }
            self.names.insert(device, named);
            changed = true;
        }
        if changed {
            self.revision += 1;
        }
        changed
    }
}
