use super::*;

impl Node {
    pub(super) fn live(&self, person: &PersonId) -> Option<Arc<Session>> {
        let friend = self.circle().friend(person).cloned()?;
        let sessions = self.shared.sessions.lock().expect("sessions");
        friend.list.devices().iter().find_map(|entry| {
            sessions
                .get(&entry.device.endpoint)
                .and_then(|live| live.session.upgrade())
                .filter(|s| s.connection().close_reason().is_none() && s.peer().person() == Some(*person))
        })
    }

    pub(super) fn live_own(&self) -> Vec<Arc<Session>> {
        self.shared.open_sessions().into_iter().filter(|s| self.shared.own_device(s.peer())).collect()
    }

    pub(super) async fn reach(&self, person: &PersonId) -> Result<(), Error> {
        let friend = self.shared.circle.read().expect("circle").friend(person).cloned();
        let friend = friend.ok_or_else(|| Error::Stream("not a friend".into()))?;
        self.deliver_to(&friend.list, &Wire::Nothing).await
    }

    pub(super) async fn deliver(&self, person: &PersonId, wire: &Wire) -> Result<(), Error> {
        let friend = self.shared.circle.read().expect("circle").friend(person).cloned();
        let friend = friend.ok_or_else(|| Error::Stream("not a friend".into()))?;
        self.deliver_to(&friend.list, wire).await
    }

    pub(super) async fn deliver_to(&self, list: &DeviceList, wire: &Wire) -> Result<(), Error> {
        let bytes = wire.encode();
        let mut delivered = false;
        let mut last = Error::Stream("no devices".into());
        for entry in list.devices() {
            let endpoint = entry.device.endpoint;
            let session = self.link(endpoint.into(), Some(list.person())).await;
            let sent = match session {
                Ok(session) => match send(&session, bytes.as_deref()).await {
                    Err(_) => {
                        self.forget(&endpoint, &session).await;
                        match self.link(endpoint.into(), Some(list.person())).await {
                            Ok(fresh) => send(&fresh, bytes.as_deref()).await,
                            Err(error) => Err(error),
                        }
                    }
                    sent => sent,
                },
                Err(error) => Err(error),
            };
            match sent {
                Ok(()) => delivered = true,
                Err(error) => last = error,
            }
        }
        if delivered { Ok(()) } else { Err(last) }
    }

    pub(super) async fn forget(&self, endpoint: &EndpointId, failed: &Arc<Session>) {
        let mut links = self.links.lock().await;
        if links.get(endpoint).is_some_and(|s| Arc::ptr_eq(s, failed)) {
            links.remove(endpoint);
        }
        drop(links);
        let mut sessions = self.shared.sessions.lock().expect("sessions");
        if sessions.get(endpoint).is_some_and(|live| std::ptr::eq(live.session.as_ptr(), Arc::as_ptr(failed))) {
            sessions.remove(endpoint);
        }
        drop(sessions);
        failed.close(0, b"gone quiet");
    }

    pub(super) async fn cached(&self, to: &EndpointId, person: Option<PersonId>) -> Option<Arc<Session>> {
        let open = |s: &Arc<Session>| s.connection().close_reason().is_none() && person.is_none_or(|p| s.peer().person() == Some(p));
        if let Some(session) = self.links.lock().await.get(to).filter(|s| open(s)) {
            return Some(session.clone());
        }
        let live = self.shared.sessions.lock().expect("sessions").get(to).and_then(|live| live.session.upgrade());
        live.filter(|s| open(s) && s.peer().purpose == Purpose::Friends)
    }

    pub(super) async fn link(&self, to: EndpointAddr, person: Option<PersonId>) -> Result<Arc<Session>, Error> {
        if let Some(session) = self.cached(&to.id, person).await {
            return Ok(session);
        }
        let gate = self.dialing.lock().await.entry(to.id).or_default().clone();
        let linked = {
            let _turn = tokio::time::timeout(GATE_TIME, gate.lock()).await;
            match self.cached(&to.id, person).await {
                Some(session) => Ok(session),
                None => self.dial_friend(to.clone(), person).await,
            }
        };
        let mut dialing = self.dialing.lock().await;
        if Arc::strong_count(&gate) == 2 {
            dialing.remove(&to.id);
        }
        linked
    }

    pub(super) async fn dial_friend(&self, to: EndpointAddr, person: Option<PersonId>) -> Result<Arc<Session>, Error> {
        let session = self.dial(to.clone(), Purpose::Friends).await?;
        if person.is_some_and(|p| session.peer().person() != Some(p)) {
            session.close(0, b"not who was asked for");
            return Err(Error::Handshake("the device belongs to someone else".into()));
        }
        if !self.shared.current(session.peer()) {
            session.close(0, b"not a current device of a person");
            return Err(Error::Handshake("not a current device of a person".into()));
        }
        let session = Arc::new(session);
        self.links.lock().await.insert(to.id, session.clone());
        tokio::spawn(serve(session.clone(), self.sender.clone(), self.shared.clone()));
        Ok(session)
    }
}

pub(super) async fn send(session: &Session, bytes: Option<&[u8]>) -> Result<(), Error> {
    let Some(bytes) = bytes else {
        return Ok(());
    };
    let sending = async {
        let mut stream = session.open_uni().await?;
        stream.send(bytes).await?;
        stream.finish().await
    };
    tokio::time::timeout(WRITE_TIME, sending).await.map_err(|_| Error::Stream("the other device stopped taking messages".into()))?
}

const WRITE_TIME: std::time::Duration = std::time::Duration::from_secs(10);

pub(super) async fn write(session: &Session, wire: &Wire) -> Result<(), Error> {
    let bytes = wire.encode().ok_or_else(|| Error::Stream("not a message that travels".into()))?;
    send(session, Some(&bytes)).await
}

pub(super) async fn accept(endpoint: Endpoint, sender: mpsc::Sender<(Peer, Message)>, shared: Arc<Shared>) {
    while let Some(incoming) = endpoint.accept().await {
        let sender = sender.clone();
        let shared = shared.clone();
        tokio::spawn(async move {
            if Source::of(&incoming.remote_addr()).is_some_and(|source| !shared.allowed(source)) {
                incoming.refuse();
                return;
            }
            let Ok(accepting) = incoming.accept() else {
                return;
            };
            let Ok(Ok(connection)) = tokio::time::timeout(STRANGER_TIME, accepting).await else {
                return;
            };
            let remote = connection.remote_id();
            if !shared.allowed(Source::Endpoint(remote)) {
                connection.close(2u32.into(), b"slow down");
                return;
            }
            let known = shared.known(&remote);
            let (pool, time) = if known { (&shared.known_handshakes, KNOWN_TIME) } else { (&shared.handshakes, STRANGER_TIME) };
            let Ok(permit) = pool.try_acquire() else {
                connection.close(2u32.into(), b"busy");
                return;
            };
            let room = shared.rooms.lock().expect("rooms").clone();
            let linking = shared.linking.lock().expect("linking").clone();
            let joining = shared.circle.read().expect("circle").is_joining();
            let admit = |peer: &Peer| match peer.purpose {
                _ if joining && !shared.own_device(peer) => false,
                _ if shared.blocked_peer(peer) => false,
                Purpose::Friends => shared.current(peer) && (peer.invited || shared.related(peer)),
                Purpose::Room => room.as_ref().is_some_and(|r| !r.is_closed()) && shared.whole(peer),
                Purpose::Link => linking.as_ref().is_some_and(|l| !l.is_closed()) && shared.current(peer),
                Purpose::Blobs => {
                    (shared.current(peer) && peer.person().is_some_and(|p| shared.owner(&peer.device.endpoint) == Some(p)))
                        || super::groups::admits(&shared, peer)
                }
                Purpose::Recover => super::recovery::answers_recovery(&shared, peer),
                Purpose::Group => super::groups::admits(&shared, peer),
            };
            let tickets = shared.circle.read().expect("circle").tickets(now());
            let session = Session::accept(connection, &Local { tickets, ..shared.local() }, time, admit).await;
            drop(permit);
            let Ok(session) = session else {
                return;
            };
            match (session.peer().purpose, room, linking) {
                (Purpose::Room, Some(room), _) => {
                    let _ = room.send(session).await;
                }
                (Purpose::Link, _, Some(linking)) => {
                    let _ = linking.send(session).await;
                }
                (Purpose::Blobs, _, _) => super::blobs::provide(session, shared).await,
                (Purpose::Recover, _, _) => super::recovery::answer(session, shared).await,
                (Purpose::Group, _, _) => super::groups::answer(session, shared).await,
                _ => serve(Arc::new(session), sender, shared).await,
            }
        });
    }
}

struct Seen(Arc<Shared>, EndpointId);

impl Seen {
    fn mark(&self) {
        self.0.seen.lock().expect("seen").insert(self.1, now());
    }
}

impl Drop for Seen {
    fn drop(&mut self) {
        self.mark();
    }
}

pub(super) async fn serve(session: Arc<Session>, sender: mpsc::Sender<(Peer, Message)>, shared: Arc<Shared>) {
    let peer = session.peer().clone();
    shared.serve(&session, peer.clone());
    let _seen = Seen(shared.clone(), session.remote());
    if shared.own_person(&peer) && shared.dropped(&peer) {
        super::own::tell_removed(session, shared).await;
        return;
    }
    if let Some(person) = peer.person().filter(|p| shared.circle.read().expect("circle").owes_farewell(p)) {
        if write(&session, &Wire::Message(Message::Remove)).await.is_ok() {
            shared.change(|circle| circle.said_farewell(&person));
        }
        let _ = tokio::time::timeout(std::time::Duration::from_secs(10), session.connection().closed()).await;
        return;
    }
    {
        let member = shared.member(&peer);
        let mut sessions = shared.sessions.lock().expect("sessions");
        sessions.retain(|_, live| live.session.strong_count() > 0);
        sessions.insert(session.remote(), super::Live { session: Arc::downgrade(&session), member });
        shared.opened.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    }
    if let Some(person) = peer.person() {
        let known = shared.circle.read().expect("circle").friend(&person).map(|f| f.list.version());
        if let (Some(known), Some(list)) = (known, &peer.list)
            && list.version() > known
        {
            let _ = write(&session, &Wire::ListsWanted { after: known }).await;
        }
        if let Some(after) = shared.own_behind(&peer)
            && let Some(presented) = &peer.list
        {
            let ours = shared.local().list;
            if ours.is_some_and(|ours| presented.follows(&ours, now())) {
                shared.follow_own(presented, Vec::new());
            } else {
                let _ = write(&session, &Wire::ListsWanted { after }).await;
            }
        }
        if let Some(welcome) = shared.welcome(&person)
            && write(&session, &welcome).await.is_ok()
        {
            shared.change_if(|circle| circle.welcomed(&person));
        }
        tell(&session, &shared, &person).await;
        if let Some(wire) = shared.presence_for(&peer)
            && (shared.own_device(&peer) || shared.circle.read().expect("circle").knows(&person, &peer.device))
        {
            let _ = write(&session, &wire).await;
        }
        let outbox = shared.circle.read().expect("circle").outbox(&person);
        if !outbox.is_empty() && shared.circle.read().expect("circle").knows(&person, &peer.device) {
            let _ = write(&session, &Wire::Letters(outbox)).await;
        }
        acknowledge(&session, &shared, &person).await;
        let pending = if shared.own_device(&peer) || shared.sibling_behind(&peer) {
            shared.circle.read().expect("circle").own_rollovers()
        } else {
            shared.circle.read().expect("circle").rollovers_for(&person)
        };
        for rollover in pending {
            if write(&session, &Wire::Rollover(Box::new(rollover))).await.is_err() {
                break;
            }
        }
        if shared.own_device(&peer) {
            let push = shared.circle.read().expect("circle").push.clone();
            let _ = write(&session, &Wire::Push(push)).await;
            super::own::send_bonds(&session, &shared).await;
        }
        let waiting = shared.circle.read().expect("circle").items.waiting_for(&session.remote(), now());
        super::direct::hand_over(&session, &shared, waiting).await;
        super::direct::send_receipts(&session, &shared).await;
        if shared.circle.read().expect("circle").knows(&person, &peer.device) {
            let push = shared.circle.read().expect("circle").push.clone();
            let _ = write(&session, &Wire::Push(push)).await;
            super::seed::send_drops(&session, &shared, &person).await;
            super::seed::ask(&session, &shared, &person).await;
        }
        shared.groups.met(&session, shared.member(&peer)).await;
        if shared.member(&peer) {
            super::gossip::share(&session, &shared).await;
        }
    }
    let mut gathered: Vec<DeviceList> = Vec::new();
    while let Ok(mut stream) = session.accept_uni().await {
        let Ok(bytes) = stream.read_all(crate::groups::MAX_GROUP_MESSAGE).await else {
            continue;
        };
        let Some(wire) = Wire::decode(&bytes) else {
            continue;
        };
        if bytes.len() > MAX_MESSAGE && !matches!(wire, Wire::Group(_)) {
            continue;
        }
        if Wire::id(&bytes).is_some_and(|id| !shared.first_time(id)) {
            continue;
        }
        let message = match wire {
            Wire::ListsWanted { after } => {
                if !shared.friendly(&peer) {
                    continue;
                }
                let lists = shared.lists_after(after);
                let (session, shared) = (session.clone(), shared.clone());
                tokio::spawn(async move {
                    for batch in crate::messages::batches(lists) {
                        if write(&session, &Wire::Lists(batch)).await.is_err() {
                            return;
                        }
                    }
                    if let Some(person) = session.peer().person() {
                        session.set_told(None);
                        tell(&session, &shared, &person).await;
                    }
                });
                None
            }
            Wire::Pointers(pointers) => {
                if shared.member(&peer) {
                    shared.gossip.take(pointers);
                    if let Some(node) = shared.node.get().and_then(std::sync::Weak::upgrade) {
                        node.pointers_arrived();
                    }
                }
                None
            }
            Wire::PointersWanted(wanted) => {
                if shared.member(&peer) {
                    let (session, shared) = (session.clone(), shared.clone());
                    tokio::spawn(async move { super::gossip::answer(&session, &shared, &wanted).await });
                }
                None
            }
            Wire::SeedWanted(tags) => {
                if let Some(asker) = peer.person().filter(|p| shared.circle.read().expect("circle").knows(p, &peer.device)) {
                    let (session, shared) = (session.clone(), shared.clone());
                    tokio::spawn(async move { super::seed::answer(&session, &shared, asker, &tags).await });
                }
                None
            }
            Wire::Group(wire) => {
                if shared.member(&peer) || shared.groups.knows(&peer.device.endpoint) {
                    shared.groups.heard(&peer, *wire).await;
                }
                None
            }
            Wire::Item(item) => {
                if !shared.member(&peer) {
                    continue;
                }
                let id = item.id;
                if shared.circle.read().expect("circle").items.confirmed(&id) {
                    let session = session.clone();
                    tokio::spawn(async move { write(&session, &Wire::Took(vec![id])).await });
                }
                shared.receive_item(&item, Some(session.remote()))
            }
            Wire::Took(ids) => {
                let endpoint = session.remote();
                shared.change(|circle| {
                    for id in &ids {
                        circle.items.delivered(&endpoint, id);
                        if !circle.items.anywhere(id) {
                            circle.seeds.delivered(id);
                        }
                    }
                });
                (!shared.own_device(&peer)).then(|| Message::Delivered { ids: ids.iter().map(|id| id.to_vec()).collect() })
            }
            Wire::Seeded(items) => {
                if peer.person().is_some_and(|p| shared.circle.read().expect("circle").knows(&p, &peer.device)) {
                    for item in items {
                        if let Some(message) = shared.receive_item(&item, None)
                            && sender.send((peer.clone(), message)).await.is_err()
                        {
                            return;
                        }
                    }
                }
                None
            }
            Wire::Lists(lists) => {
                gathered.extend(lists);
                gathered.sort_by_key(DeviceList::version);
                gathered.dedup_by_key(|l| (l.person(), l.version()));
                let extra = gathered.len().saturating_sub(super::HISTORY);
                gathered.drain(..extra);
                shared.fill(&peer, gathered.clone());
                None
            }
            Wire::Names(names) => {
                if shared.own_device(&peer)
                    && let Some(list) = shared.local().list
                {
                    let names = names.into_iter().filter(|(device, _)| list.find(device).is_some()).collect();
                    shared.change_if(|circle| circle.merge_names(names, now()));
                }
                None
            }
            Wire::Colors(colors) => {
                if shared.own_device(&peer)
                    && let Some(list) = shared.local().list
                {
                    let colors = colors.into_iter().filter(|(device, _)| list.find(device).is_some()).collect();
                    shared.change_if(|circle| circle.merge_colors(colors, now()));
                }
                None
            }
            Wire::Bonds(bonds) => {
                if shared.own_device(&peer) {
                    let mut wanted = Vec::new();
                    shared.change_if(|circle| {
                        let before = circle.revision();
                        wanted = circle.merge_bonds(*bonds, now());
                        circle.revision() != before
                    });
                    shared.settled.send_replace(true);
                    if !wanted.is_empty() {
                        let session = session.clone();
                        tokio::spawn(async move { write(&session, &Wire::BondsWanted(wanted)).await });
                    }
                }
                None
            }
            Wire::BondsWanted(wanted) => {
                if shared.own_device(&peer) {
                    let (session, shared) = (session.clone(), shared.clone());
                    tokio::spawn(async move { super::own::answer_bonds(&session, &shared, &wanted).await });
                }
                None
            }
            Wire::Bonded(entries) => {
                if shared.own_device(&peer) {
                    shared.change(|circle| circle.merge_bonded(entries, now()));
                }
                None
            }
            Wire::Letters(letters) => {
                let Some(person) = peer.person().filter(|p| shared.circle.read().expect("circle").knows(p, &peer.device)) else {
                    continue;
                };
                let fresh = shared.surface_letters(&person, session.remote(), letters);
                for (id, letter) in fresh {
                    if sender.send((peer.clone(), Message::Letter { id: id.to_vec(), sent: letter.sent, body: letter.body })).await.is_err()
                    {
                        return;
                    }
                }
                None
            }
            Wire::LettersRead { device, up_to } => {
                if let Some(person) = peer.person().filter(|p| shared.circle.read().expect("circle").knows(p, &peer.device))
                    && device == shared.local().device.public().endpoint
                {
                    shared.change(|circle| circle.acked(&person, up_to));
                }
                None
            }
            Wire::Rollover(rollover) if shared.local().list.is_some_and(|l| l.person() == rollover.0.from()) => {
                shared.follow_own_rollover(*rollover);
                None
            }
            Wire::Rollover(rollover) => {
                let to = rollover.0.to();
                let moved = shared.take(&peer, Wire::Rollover(rollover));
                if shared.circle.read().expect("circle").friend(&to).is_some() {
                    let (session, shared) = (session.clone(), shared.clone());
                    tokio::spawn(async move {
                        if write(&session, &Wire::Followed(to)).await.is_ok() {
                            tell(&session, &shared, &to).await;
                        }
                    });
                }
                moved
            }
            Wire::Rejoin { name, half, recovery, proof, reply } => {
                super::recovery::take_rejoin(&session, &shared, &peer, (name, half, recovery, proof, reply))
            }
            Wire::Followed(to) => {
                let message = shared.take(&peer, Wire::Followed(to));
                session.set_told(None);
                message
            }
            wire => shared.take(&peer, wire),
        };
        if let Some(person) = peer.person() {
            tell(&session, &shared, &person).await;
        }
        if let Some(message) = message
            && sender.send((peer.clone(), message)).await.is_err()
        {
            return;
        }
    }
}

pub(super) async fn acknowledge(session: &Session, shared: &Shared, person: &PersonId) {
    if !shared.circle.read().expect("circle").knows(person, &session.peer().device) {
        return;
    }
    let device = session.remote();
    let due = shared.circle.read().expect("circle").ack_due(person).into_iter().find(|(d, _)| *d == device);
    if let Some((_, up_to)) = due
        && write(session, &Wire::LettersRead { device, up_to }).await.is_ok()
    {
        shared.change(|circle| circle.acked_by_me(person, &device, up_to));
    }
}

pub(super) async fn tell(session: &Session, shared: &Shared, person: &PersonId) {
    if !shared.circle.read().expect("circle").knows(person, &session.peer().device) {
        return;
    }
    let Some((finding, half)) = shared.circle.read().expect("circle").keys_for(person) else { return };
    let recovery = shared.circle.read().expect("circle").recovery_key();
    let encoded = postcard::to_stdvec(&(finding, half, recovery)).expect("keys encode");
    let told = crate::suite::derive(crate::suite::SUITE_1, "told keys", &[&encoded]);
    if session.told() == Some(told) {
        return;
    }
    if write(session, &Wire::Keys { finding, half, recovery }).await.is_ok() {
        session.set_told(Some(told));
    }
}
