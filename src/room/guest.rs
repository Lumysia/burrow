use super::*;

impl Shared {
    pub(super) fn take_roster(&self, roster: Control, session: &Arc<Session>) -> Result<(), Unproven> {
        let Control::Roster { mut members, you, token, host } = roster else { return Err(Unproven::Missing) };
        if !bool::from(token.ct_eq(&host_token(&self.secret, session))) {
            return Err(Unproven::Wrong);
        }
        let device = session.peer().device.clone();
        let host = host.filter(|list| list.verify().is_ok() && list.find(&device.endpoint).is_some_and(|e| e.device == device));
        let host = host.ok_or(Unproven::Wrong)?;
        if !self.node.upgrade().is_some_and(|node| node.guard(session, Some((*host).clone()))) {
            return Err(Unproven::Wrong);
        }
        for member in members.iter_mut().filter(|m| m.slot == HOST) {
            (member.person, member.device, member.host) = (host.person(), device.endpoint, true);
        }
        self.slot.store(you, Ordering::Relaxed);
        *self.members.lock().expect("members") = members;
        Ok(())
    }

    pub(super) async fn prove(&self, session: &Arc<Session>) -> Result<(), Unproven> {
        send_control(session.clone(), Control::Hello { name: self.name.clone(), token: token(&self.secret, session) });
        let roster = async {
            loop {
                let mut stream = session.accept_uni().await.ok()?;
                let Ok(bytes) = stream.read_all(1 + MAX_CONTROL).await else { continue };
                if let Some((&UNI_CONTROL, rest)) = bytes.split_first()
                    && let Some(roster @ Control::Roster { .. }) = crate::strict(rest)
                {
                    return Some(roster);
                }
            }
        };
        match tokio::time::timeout(HELLO_TIME, roster).await {
            Ok(Some(roster)) => self.take_roster(roster, session),
            _ => Err(Unproven::Missing),
        }
    }

    pub(super) async fn guest_side(self: Arc<Self>, node: Arc<Node>, host: EndpointAddr, mut session: Arc<Session>) {
        loop {
            *self.host.lock().expect("host") = Some(session.clone());
            self.carry(session.clone(), HOST).await;
            let reason = session.connection().close_reason();
            if let Some(ConnectionError::ApplicationClosed(close)) = &reason
                && [u64::from(CLOSED), u64::from(DENIED)].contains(&close.error_code.into_inner())
            {
                self.ended.store(true, Ordering::Relaxed);
                self.tell(RoomEvent::Ended { reason: String::from_utf8_lossy(&close.reason).into_owned() });
                return;
            }
            self.tell(RoomEvent::Reconnecting { reason: reason.map(|r| r.to_string()).unwrap_or_default() });
            let (mut wait, lost) = (RETRY_FIRST, Instant::now());
            session = loop {
                tokio::time::sleep(wait).await;
                wait = (wait * 2).min(RETRY_MOST);
                let Ok(session) = node.dial_room(host.clone(), Some(&super::record_key(&self.secret))).await else { continue };
                let session = Arc::new(session);
                match self.prove(&session).await {
                    Ok(()) => break session,
                    Err(unproven) => {
                        session.close(DENIED, unproven.reason());
                        if unproven == Unproven::Wrong {
                            self.ended.store(true, Ordering::Relaxed);
                            self.tell(RoomEvent::Ended { reason: String::from_utf8_lossy(unproven.reason()).into_owned() });
                            return;
                        }
                    }
                }
            };
            self.tell(RoomEvent::Reconnected { after: lost.elapsed() });
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Unproven {
    Missing,
    Wrong,
}

impl Unproven {
    pub(super) fn reason(self) -> &'static [u8] {
        match self {
            Self::Missing => b"the host did not show it knows the room's secret",
            Self::Wrong => b"the host does not know the room's secret",
        }
    }
}

pub(super) async fn pipe(mut from: Receiver, mut to: Sender) {
    loop {
        match from.recv().await {
            Ok(Some(frame)) => {
                if to.send(&frame).await.is_err() {
                    return;
                }
            }
            Ok(None) => {
                let _ = to.finish().await;
                return;
            }
            Err(_) => return,
        }
    }
}

pub(super) fn send_control(session: Arc<Session>, control: Control) -> oneshot::Receiver<()> {
    let bytes = [[UNI_CONTROL].as_slice(), &encode(&control)].concat();
    let (opened, wait) = oneshot::channel();
    tokio::spawn(async move {
        let Ok(mut stream) = session.open_uni().await else { return };
        let _ = opened.send(());
        if stream.send(&bytes).await.is_ok() {
            let _ = stream.finish().await;
        }
    });
    wait
}
