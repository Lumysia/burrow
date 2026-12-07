use std::collections::BTreeMap;

use iroh::EndpointId;
use serde::{Deserialize, Serialize};

use super::{Circle, Stamp};

pub(crate) const MAX_COLOR: usize = 32;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Stamped<T> {
    pub(super) value: T,
    pub(super) stamp: Stamp,
}

pub(crate) type Named = Stamped<String>;
pub(crate) type Colored = Stamped<Option<String>>;

fn set<T: PartialEq>(map: &mut BTreeMap<EndpointId, Stamped<T>>, device: EndpointId, value: T, now: u64) -> bool {
    let before = map.get(&device);
    if before.is_some_and(|s| s.value == value) {
        return false;
    }
    let stamp = Stamp::after(now, before.map(|s| s.stamp));
    map.insert(device, Stamped { value, stamp });
    true
}

fn merge<T>(
    map: &mut BTreeMap<EndpointId, Stamped<T>>,
    offered: Vec<(EndpointId, Stamped<T>)>,
    now: u64,
    fits: impl Fn(&T) -> bool,
) -> bool {
    let mut changed = false;
    for (device, stamped) in offered {
        if !fits(&stamped.value)
            || stamped.stamp.at > now.saturating_add(crate::identity::SKEW)
            || map.get(&device).is_some_and(|s| s.stamp >= stamped.stamp)
        {
            continue;
        }
        map.insert(device, stamped);
        changed = true;
    }
    changed
}

fn listed<T: Clone>(map: &BTreeMap<EndpointId, Stamped<T>>) -> Vec<(EndpointId, Stamped<T>)> {
    map.iter().map(|(d, s)| (*d, s.clone())).collect()
}

pub(crate) fn color_fits(color: &Option<String>) -> bool {
    color.as_ref().is_none_or(|c| !c.is_empty() && c.len() <= MAX_COLOR)
}

impl Circle {
    pub(crate) fn device_name(&self, device: &EndpointId) -> Option<&str> {
        self.names.get(device).map(|n| n.value.as_str())
    }

    pub(crate) fn device_color(&self, device: &EndpointId) -> Option<&str> {
        self.colors.get(device).and_then(|c| c.value.as_deref())
    }

    pub(crate) fn name_device(&mut self, device: EndpointId, name: String, now: u64) -> bool {
        let changed = set(&mut self.names, device, name, now);
        self.revision += u64::from(changed);
        changed
    }

    pub(crate) fn color_device(&mut self, device: EndpointId, color: Option<String>, now: u64) -> bool {
        let changed = set(&mut self.colors, device, color, now);
        self.revision += u64::from(changed);
        changed
    }

    pub(crate) fn names(&self) -> Vec<(EndpointId, Named)> {
        listed(&self.names)
    }

    pub(crate) fn colors(&self) -> Vec<(EndpointId, Colored)> {
        listed(&self.colors)
    }

    pub(crate) fn merge_names(&mut self, offered: Vec<(EndpointId, Named)>, now: u64) -> bool {
        let changed = merge(&mut self.names, offered, now, |name| name.len() <= crate::identity::MAX_LABEL);
        self.revision += u64::from(changed);
        changed
    }

    pub(crate) fn merge_colors(&mut self, offered: Vec<(EndpointId, Colored)>, now: u64) -> bool {
        let changed = merge(&mut self.colors, offered, now, color_fits);
        self.revision += u64::from(changed);
        changed
    }
}
