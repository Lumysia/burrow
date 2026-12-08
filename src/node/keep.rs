use std::time::Instant;

use super::*;

const KEEP_EVERY: Duration = if cfg!(test) { Duration::from_secs(2) } else { Duration::from_secs(3 * 60) };
const KEEP_MOST: Duration = if cfg!(test) { Duration::from_secs(8) } else { Duration::from_secs(30 * 60) };
const AT_ONCE: usize = 4;

impl Node {
    pub fn own_devices_met(&self) -> tokio::sync::broadcast::Receiver<EndpointId> {
        self.shared.met.subscribe()
    }

    pub async fn send_history(&self, device: EndpointId, bytes: Vec<u8>) -> Result<(), Error> {
        let me = self.person().ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        if !self.own_list().is_some_and(|list| list.find(&device).is_some()) || device == self.id() {
            return Err(Error::Refused("history goes only to this person's other devices".into()));
        }
        let session = self.link(device.into(), Some(me)).await?;
        super::links::send(&session, Wire::Message(Message::History { bytes }).encode().as_deref()).await
    }

    pub fn reconnect(&self) {
        self.shared.keep.notify_one();
    }

    fn kept(&self) -> Vec<(EndpointId, PersonId)> {
        let me = self.id();
        let mut kept: Vec<(EndpointId, PersonId)> =
            self.own_list().map(|list| list.devices().iter().map(|e| (e.device.endpoint, list.person())).collect()).unwrap_or_default();
        let circle = self.shared.circle.read().expect("circle");
        for (person, friend) in circle.friends() {
            kept.extend(friend.list.devices().iter().map(|e| (e.device.endpoint, *person)));
        }
        kept.retain(|(endpoint, _)| *endpoint != me);
        kept
    }
}

fn wait_after(failures: u32) -> Duration {
    KEEP_EVERY.saturating_mul(1 << failures.saturating_sub(1).min(16)).min(KEEP_MOST)
}

pub(super) async fn keep_friends(node: std::sync::Weak<Node>, nudge: Arc<tokio::sync::Notify>) {
    let mut tries: HashMap<EndpointId, (Instant, u32)> = HashMap::new();
    loop {
        let Some(strong) = node.upgrade() else { return };
        let now = Instant::now();
        let kept = strong.kept();
        tries.retain(|endpoint, _| kept.iter().any(|(e, _)| e == endpoint));
        let due: Vec<(EndpointId, PersonId)> = kept
            .into_iter()
            .filter(|(endpoint, _)| !strong.connected(endpoint) && tries.get(endpoint).is_none_or(|(next, _)| *next <= now))
            .collect();
        let tries_now = due.into_iter().map(|(endpoint, person)| {
            let strong = strong.clone();
            async move { (endpoint, strong.link(endpoint.into(), Some(person)).await.is_ok()) }
        });
        let linked: Vec<(EndpointId, bool)> =
            futures_util::StreamExt::collect(futures_util::StreamExt::buffer_unordered(futures_util::stream::iter(tries_now), AT_ONCE))
                .await;
        for (endpoint, ok) in linked {
            if ok {
                tries.remove(&endpoint);
            } else {
                let failures = tries.get(&endpoint).map_or(0, |(_, f)| *f) + 1;
                tries.insert(endpoint, (Instant::now() + wait_after(failures), failures));
            }
        }
        drop(strong);
        tokio::select! {
            _ = tokio::time::sleep(jittered(KEEP_EVERY)) => {}
            _ = nudge.notified() => tries.clear(),
        }
    }
}

#[cfg(test)]
#[test]
fn an_unreachable_device_is_tried_less_and_less_often() {
    assert_eq!(wait_after(1), KEEP_EVERY);
    assert_eq!(wait_after(2), KEEP_EVERY * 2);
    assert_eq!(wait_after(40), KEEP_MOST);
}
