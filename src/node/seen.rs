use super::*;

pub(super) const MAX_SEEN: usize = 1024;
const HOUR: u64 = 60 * 60;

impl Shared {
    pub(super) fn seen_marks(&self) -> Vec<(EndpointId, u64)> {
        let me = self.local().device.endpoint();
        let mut marks: Vec<(EndpointId, u64)> = self.seen.lock().expect("seen").iter().map(|(d, at)| (*d, *at)).collect();
        marks.retain(|(device, _)| *device != me);
        marks.sort_by_key(|(_, at)| std::cmp::Reverse(*at));
        marks.truncate(MAX_SEEN - 1);
        marks.push((me, now()));
        marks
    }

    pub(super) fn carried_seen(&self) -> Vec<(EndpointId, u64)> {
        self.seen_marks().into_iter().map(|(device, at)| (device, at - at % HOUR)).collect()
    }

    pub(super) fn take_seen(&self, marks: Vec<(EndpointId, u64)>) {
        let (me, latest) = (self.local().device.endpoint(), now().saturating_add(crate::identity::SKEW));
        let mut seen = self.seen.lock().expect("seen");
        for (device, at) in marks.into_iter().take(MAX_SEEN) {
            if device == me || at > latest {
                continue;
            }
            let kept = seen.entry(device).or_default();
            *kept = (*kept).max(at);
        }
    }
}

impl Node {
    pub fn saw(&self, marks: Vec<(EndpointId, u64)>) {
        self.shared.take_seen(marks);
    }
}
