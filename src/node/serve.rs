use super::links::*;
use super::*;

struct Ended(Arc<Session>);

impl Drop for Ended {
    fn drop(&mut self) {
        tracing::debug!(target: "burrow", remote = %self.0.remote(), reason = ?self.0.connection().close_reason(), "a friend session ended");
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
    let _ended = Ended(session.clone());
    shared.serve(&session, peer.clone());
    let _seen = Seen(shared.clone(), session.remote());
    shared.compat.lock().expect("compat").insert(session.remote(), peer.compat());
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
            let _ = shared.met.send(session.remote());
            let push = shared.circle.read().expect("circle").push.clone();
            let _ = write(&session, &Wire::Push(push)).await;
            let _ = write(&session, &Wire::Mail(shared.mail_entries_for(&peer))).await;
            super::own::send_bonds(&session, &shared).await;
            let notes = shared.circle.read().expect("circle").notes().clone();
            let _ = write(&session, &Wire::Notes(Box::new(notes))).await;
            let _ = write(&session, &Wire::Sent(shared.sent_marks())).await;
            let _ = write(&session, &Wire::Seen(shared.seen_marks())).await;
        }
        let waiting = shared.circle.read().expect("circle").items.waiting_for(&session.remote(), now());
        super::direct::hand_over(&session, &shared, waiting).await;
        super::direct::send_receipts(&session, &shared).await;
        if shared.circle.read().expect("circle").knows(&person, &peer.device) {
            let push = shared.circle.read().expect("circle").push.clone();
            let _ = write(&session, &Wire::Push(push)).await;
            let _ = write(&session, &Wire::Mail(shared.mail_entries_for(&peer))).await;
            super::seed::send_drops(&session, &shared, &person).await;
            super::seed::ask(&session, &shared, &person).await;
            if let Some(node) = shared.node.get().and_then(std::sync::Weak::upgrade) {
                node.hand_waiting(person, &session).await;
                shared.carry_own(person, &session).await;
                let offers = node.offers_for(&person);
                if !offers.is_empty() {
                    let _ = write(&session, &Wire::Mailboxes(offers)).await;
                }
            }
        }
        shared.groups.met(&session, shared.member(&peer)).await;
        if shared.member(&peer) {
            super::gossip::share(&session, &shared).await;
        }
    }
    let mut gathered: Vec<DeviceList> = Vec::new();
    let mut keyed = shared.member(&peer);
    if keyed {
        super::receive::send_receive_key(&session, &shared).await;
        super::home::send_reach(&session, &shared).await;
    }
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
                if !shared.own_device(&peer)
                    && let (Some(person), Some(node)) = (peer.person(), shared.node.get().and_then(std::sync::Weak::upgrade))
                {
                    let ids = ids.clone();
                    tokio::spawn(async move { node.withdraw_letters(person, &ids).await });
                }
                if shared.own_device(&peer) {
                    shared.held_by_own_device(&ids).then_some(Message::Reached)
                } else {
                    if let Some(person) = peer.person() {
                        shared.delivered_to(person, &ids);
                    }
                    Some(Message::Delivered { ids: ids.iter().map(|id| id.to_vec()).collect() })
                }
            }
            Wire::RoomAsk(ask) => {
                if shared.knows(&peer)
                    && let Some(node) = shared.node.get().and_then(std::sync::Weak::upgrade)
                {
                    let session = session.clone();
                    tokio::spawn(async move {
                        if let Some(host) = node.room_offer(&ask).await {
                            let _ = write(&session, &Wire::RoomAt(ask, host)).await;
                        }
                    });
                }
                None
            }
            Wire::Hold { tag, item, blobs } => {
                if let Some(person) = peer.person().filter(|p| shared.circle.read().expect("circle").knows(p, &peer.device)) {
                    let id = item.id;
                    if shared.take_hold(person, tag, *item, blobs) {
                        let session = session.clone();
                        tokio::spawn(async move { write(&session, &Wire::Holding(vec![id])).await });
                    }
                }
                None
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
        if !keyed && shared.member(&peer) {
            keyed = true;
            super::receive::send_receive_key(&session, &shared).await;
            super::home::send_reach(&session, &shared).await;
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
