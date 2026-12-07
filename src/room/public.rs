use std::{future::Future, pin::Pin};

use super::*;

pub(crate) type Farewell = Pin<Box<dyn Future<Output = ()> + Send>>;

pub(crate) struct Public {
    pub(crate) payload: Mutex<Option<tokio::sync::watch::Sender<Vec<u8>>>>,
    pub(crate) farewell: Mutex<Option<Farewell>>,
}

impl Public {
    pub(super) fn end(&self, node: &Arc<Node>) {
        self.payload.lock().expect("payload").take();
        let farewell = self.farewell.lock().expect("farewell").take();
        let closing = node.clone();
        let _runtime = node.enter();
        tokio::spawn(async move {
            if let Some(farewell) = farewell {
                farewell.await;
            }
            closing.close().await;
        });
    }
}

impl Room {
    pub(crate) fn make_public(&self, public: Public, places: u16) {
        self.shared.places.store(places, Ordering::Relaxed);
        let _ = self.public.set(public);
    }

    pub fn is_public(&self) -> bool {
        self.public.get().is_some()
    }

    pub fn places(&self) -> Option<u16> {
        let places = self.shared.places.load(Ordering::Relaxed);
        (places != EVERYONE).then_some(places)
    }

    pub fn set_payload(&self, payload: Vec<u8>) -> Result<(), Error> {
        if payload.len() > crate::lobby::MAX_PAYLOAD {
            return Err(Error::Refused(format!("a listing's payload is at most {} bytes", crate::lobby::MAX_PAYLOAD)));
        }
        let listing = self.public.get().and_then(|p| p.payload.lock().expect("payload").clone());
        listing.ok_or_else(|| Error::Refused("only the host of an open public room has a listing".into()))?.send_replace(payload);
        Ok(())
    }

    pub fn kick(&self, slot: u16) -> Result<(), Error> {
        if !self.shared.hosting {
            return Err(Error::Refused("only the host can kick".into()));
        }
        let guest = self.shared.guests.lock().expect("guests").remove(&slot);
        let guest = guest.ok_or_else(|| Error::Refused(format!("no guest in slot {slot}")))?;
        self.shared.kicked.lock().expect("kicked").insert(guest.device);
        if let Some(session) = guest.session {
            session.close(DENIED, KICKED);
        }
        self.shared.tell(RoomEvent::Left { slot, name: guest.name });
        self.shared.publish();
        Ok(())
    }

    pub fn ignore(&self, slot: u16, ignored: bool) -> Result<(), Error> {
        let mine = self.slot();
        let member = self.members().into_iter().find(|m| m.slot == slot && m.slot != mine);
        let device = member.ok_or_else(|| Error::Refused(format!("no other member in slot {slot}")))?.device;
        let mut set = self.shared.ignored.lock().expect("ignored");
        if ignored {
            set.insert(device);
        } else {
            set.remove(&device);
        }
        Ok(())
    }
}

impl Shared {
    pub(super) fn ignores(&self, slot: u16) -> bool {
        let ignored = self.ignored.lock().expect("ignored");
        if ignored.is_empty() {
            return false;
        }
        let device = if self.hosting {
            self.guests.lock().expect("guests").get(&slot).map(|g| g.device)
        } else {
            self.members.lock().expect("members").iter().find(|m| m.slot == slot).map(|m| m.device)
        };
        device.is_some_and(|device| ignored.contains(&device))
    }
}
