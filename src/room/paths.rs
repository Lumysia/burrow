use serde::{Deserialize, Serialize};

use super::*;

const SHARE_EVERY: Duration = Duration::from_secs(3);
const NOTICEABLE_MS: u32 = 5;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RoomPath {
    pub slot: u16,
    pub rtt: Duration,
    pub relay: Option<String>,
}

fn path(slot: u16, session: &Session) -> Option<RoomPath> {
    let paths = session.connection().paths();
    let chosen = paths.iter().find(|p| p.is_selected())?;
    let relay = match chosen.remote_addr() {
        iroh::TransportAddr::Relay(url) => Some(url.host_str().unwrap_or_default().trim_end_matches('.').to_owned()),
        _ => None,
    };
    Some(RoomPath { slot, rtt: chosen.rtt(), relay })
}

fn noticeably_different(before: &[RoomPath], now: &[RoomPath]) -> bool {
    before.len() != now.len()
        || before.iter().zip(now).any(|(a, b)| {
            let (was, is) = (a.rtt.as_millis(), b.rtt.as_millis());
            a.slot != b.slot || a.relay != b.relay || was.abs_diff(is) > u128::from(NOTICEABLE_MS).max(was / 5)
        })
}

impl Shared {
    pub(super) fn measured(&self) -> Vec<RoomPath> {
        let sessions: Vec<(u16, Arc<Session>)> = if self.hosting {
            self.guests.lock().expect("guests").iter().filter_map(|(slot, g)| Some((*slot, g.session.clone()?))).collect()
        } else {
            self.host.lock().expect("host").clone().map(|s| (HOST, s)).into_iter().collect()
        };
        let mut paths: Vec<RoomPath> =
            sessions.into_iter().filter(|(_, s)| s.connection().close_reason().is_none()).filter_map(|(slot, s)| path(slot, &s)).collect();
        paths.sort_by_key(|p| p.slot);
        paths
    }

    pub(super) async fn share_paths(self: Arc<Self>) {
        let mut said: Vec<RoomPath> = Vec::new();
        loop {
            tokio::time::sleep(SHARE_EVERY).await;
            let now = self.measured();
            if !noticeably_different(&said, &now) {
                continue;
            }
            let sessions: Vec<Arc<Session>> = self.guests.lock().expect("guests").values().filter_map(|g| g.session.clone()).collect();
            for session in sessions {
                send_control(session, Control::Paths(now.clone()));
            }
            said = now;
        }
    }
}

impl Room {
    pub fn paths(&self) -> Vec<RoomPath> {
        self.shared.measured()
    }

    pub fn host_paths(&self) -> Vec<RoomPath> {
        if self.shared.hosting {
            return self.shared.measured();
        }
        self.shared.host_paths.lock().expect("host paths").clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(slot: u16, ms: u64, relay: Option<&str>) -> RoomPath {
        RoomPath { slot, rtt: Duration::from_millis(ms), relay: relay.map(str::to_owned) }
    }

    #[test]
    fn small_wobbles_are_not_worth_sending() {
        let before = [at(1, 40, None), at(2, 100, Some("relay"))];
        assert!(!noticeably_different(&before, &[at(1, 44, None), at(2, 118, Some("relay"))]));
        assert!(noticeably_different(&before, &[at(1, 60, None), at(2, 100, Some("relay"))]));
        assert!(noticeably_different(&before, &[at(1, 40, Some("relay")), at(2, 100, Some("relay"))]));
        assert!(noticeably_different(&before, &[at(1, 40, None)]));
    }
}
