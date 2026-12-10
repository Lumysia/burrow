use super::*;

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub(super) enum Source {
    Ip(std::net::IpAddr),
    Endpoint(EndpointId),
}

impl Source {
    pub(super) fn of(addr: &IncomingAddr) -> Option<Self> {
        match addr {
            IncomingAddr::Ip(addr) => Some(Self::Ip(match addr.ip().to_canonical() {
                std::net::IpAddr::V6(ip) => std::net::IpAddr::V6((u128::from(ip) & !0u128 << 64).into()),
                ip => ip,
            })),
            IncomingAddr::Relay { endpoint_id, .. } => Some(Self::Endpoint(*endpoint_id)),
            _ => None,
        }
    }
}

impl Shared {
    pub(super) fn known(&self, endpoint: &EndpointId) -> bool {
        let own = self.local.read().expect("local").list.as_ref().is_some_and(|list| list.find(endpoint).is_some());
        own || self.circle.read().expect("circle").friends().any(|(_, friend)| friend.list.find(endpoint).is_some())
    }

    pub(super) fn allowed(&self, from: Source) -> bool {
        let mut recent = self.recent.lock().expect("recent");
        let now = std::time::Instant::now();
        recent.retain(|_, (since, _)| now.duration_since(*since) < RATE_WINDOW);
        let (_, count) = recent.entry(from).or_insert((now, 0));
        *count += 1;
        *count <= RATE_PER_SOURCE
    }

    pub(super) fn first_time(&self, id: u64) -> bool {
        let mut heard = self.heard.lock().expect("heard");
        if heard.contains(&id) {
            return false;
        }
        if heard.len() >= HEARD {
            heard.pop_front();
        }
        heard.push_back(id);
        true
    }

    pub(super) fn local(&self) -> Local {
        self.local.read().expect("local").clone()
    }

    pub(super) fn current(&self, peer: &Peer) -> bool {
        self.standing(peer).is_some()
    }

    pub(super) fn whole(&self, peer: &Peer) -> bool {
        self.standing(peer) == Some(true)
    }

    pub(super) fn members_where(&self, to: impl Fn(&Peer) -> bool) -> Vec<Arc<Session>> {
        let sessions = self.sessions.lock().expect("sessions");
        sessions
            .values()
            .filter_map(|live| live.session.upgrade())
            .filter(|s| s.connection().close_reason().is_none() && to(s.peer()))
            .filter(|s| {
                self.own_device(s.peer())
                    || s.peer().person().is_some_and(|p| self.circle.read().expect("circle").knows(&p, &s.peer().device))
            })
            .collect()
    }

    pub(super) async fn tell_presence(&self, to: impl Fn(&Peer) -> bool) {
        for session in self.members_where(to) {
            if let Some(wire) = self.presence_for(session.peer()) {
                let _ = write(&session, &wire).await;
            }
        }
    }

    pub(super) fn presence_for(&self, peer: &Peer) -> Option<Wire> {
        let (own, friends) = self.presence.lock().expect("presence").clone()?;
        Some(Wire::Message(Message::Presence(if self.own_device(peer) { own } else { friends })))
    }

    pub(super) fn own_device(&self, peer: &Peer) -> bool {
        self.local
            .read()
            .expect("local")
            .list
            .as_ref()
            .is_some_and(|l| peer.person() == Some(l.person()) && l.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device))
    }

    pub(super) fn sibling_behind(&self, peer: &Peer) -> bool {
        let Some(person) = peer.person() else { return false };
        let named = self
            .local
            .read()
            .expect("local")
            .list
            .as_ref()
            .is_some_and(|l| l.person() != person && l.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device));
        named && self.circle.read().expect("circle").moved_from(&person)
    }

    pub(super) fn sibling_ahead(&self, peer: &Peer) -> bool {
        let (Some(theirs), local) = (&peer.list, self.local.read().expect("local")) else { return false };
        let Some(ours) = &local.list else { return false };
        let me = local.device.public();
        theirs.person() != ours.person()
            && ours.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device)
            && theirs.find(&me.endpoint).is_some_and(|e| e.device == me)
    }

    pub(super) fn standing(&self, peer: &Peer) -> Option<bool> {
        let Some(list) = &peer.list else {
            return None;
        };
        if self.sibling_behind(peer) || self.sibling_ahead(peer) {
            return Some(true);
        }
        if let Some(own) = self.own_standing(peer, list) {
            return own;
        }
        let seen = self.circle.write().expect("circle").see(list, &peer.device, now());
        match seen {
            Seen::Updated => {
                self.changed();
                return Some(true);
            }
            Seen::Current => return Some(true),
            Seen::Gap(_) => return Some(false),
            Seen::Stale => return None,
            Seen::Stranger => {}
        }
        let mut strangers = self.strangers.write().expect("strangers");
        match strangers.get(&list.person()) {
            Some(known) if known == list => Some(true),
            Some(known) if !list.follows(known, now()) => {
                known.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device).then_some(true)
            }
            _ => {
                if strangers.len() >= MAX_STRANGERS {
                    strangers.clear();
                }
                strangers.insert(list.person(), list.clone());
                Some(true)
            }
        }
    }

    pub(super) fn change<R>(&self, f: impl FnOnce(&mut Circle) -> R) -> R {
        let result = f(&mut self.circle.write().expect("circle"));
        self.changed();
        result
    }

    pub(super) fn change_if(&self, f: impl FnOnce(&mut Circle) -> bool) -> bool {
        let changed = f(&mut self.circle.write().expect("circle"));
        if changed {
            self.changed();
        }
        changed
    }

    pub(super) fn changed(&self) {
        self.changes.send_modify(|count| *count += 1);
        self.close_revoked();
        self.share_bonds();
    }

    pub(super) fn surface_letters(&self, person: &PersonId, from: EndpointId, letters: Vec<Letter>) -> Vec<([u8; 16], Letter)> {
        let fresh = self.circle.read().expect("circle").receive_letters(person, from, letters);
        let mut surfaced = self.letters.lock().expect("letters");
        fresh
            .into_iter()
            .filter_map(|letter| {
                let id = letter_ref(&from, letter.number);
                surfaced.insert(id, (*person, from, letter.number)).is_none().then_some((id, letter))
            })
            .collect()
    }

    pub(super) fn welcome(&self, person: &PersonId) -> Option<Wire> {
        let circle = self.circle.read().expect("circle");
        circle.welcome_reply(person)?;
        let friend = circle.friend(person)?;
        Some(Wire::Accept { name: friend.shown_as.clone(), finding: *circle.finding(), half: friend.mine, recovery: circle.recovery_key() })
    }

    pub(super) fn related(&self, peer: &Peer) -> bool {
        self.friendly(peer)
            || self.sibling_ahead(peer)
            || peer.person().is_some_and(|person| self.circle.read().expect("circle").has_asked(&person))
            || peer.person().is_some_and(|person| self.circle.read().expect("circle").owes_farewell(&person))
            || self.circle.read().expect("circle").recovering_now(now())
    }

    pub(super) fn friendly(&self, peer: &Peer) -> bool {
        let Some(person) = peer.person() else { return false };
        self.local.read().expect("local").list.as_ref().is_some_and(|l| l.person() == person)
            || self
                .circle
                .read()
                .expect("circle")
                .friends()
                .any(|(known, friend)| *known == person || friend.list.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device))
    }

    pub(super) fn dropped(&self, peer: &Peer) -> bool {
        let Some(person) = peer.person() else { return false };
        let named = |list: &DeviceList| list.find(&peer.device.endpoint).is_some_and(|e| e.device == peer.device);
        if let Some(own) = self.local.read().expect("local").list.as_ref().filter(|l| l.person() == person) {
            return !named(own);
        }
        self.circle.read().expect("circle").friend(&person).is_some_and(|friend| !named(&friend.list))
    }

    pub(super) fn own_person(&self, peer: &Peer) -> bool {
        self.local.read().expect("local").list.as_ref().is_some_and(|l| Some(l.person()) == peer.person())
    }

    pub(super) fn member(&self, peer: &Peer) -> bool {
        self.own_device(peer) || peer.person().is_some_and(|p| self.circle.read().expect("circle").knows(&p, &peer.device))
    }

    pub(super) fn serve(&self, session: &Arc<Session>, peer: Peer) {
        let mut serving = self.serving.lock().expect("serving");
        serving.retain(|(s, _)| s.strong_count() > 0 && !std::ptr::eq(s.as_ptr(), Arc::as_ptr(session)));
        serving.push((Arc::downgrade(session), peer));
    }

    pub(super) fn open_sessions(&self) -> Vec<Arc<Session>> {
        let serving = self.serving.lock().expect("serving");
        serving.iter().filter_map(|(s, _)| s.upgrade()).filter(|s| s.connection().close_reason().is_none()).collect()
    }

    pub(super) fn close_revoked(&self) {
        let serving: Vec<(Arc<Session>, Peer)> =
            self.serving.lock().expect("serving").iter().filter_map(|(s, peer)| Some((s.upgrade()?, peer.clone()))).collect();
        for (session, peer) in serving {
            if self.dropped(&peer) && peer.purpose == Purpose::Friends && self.own_person(&peer) {
                if let Some(shared) = self.node.get().and_then(std::sync::Weak::upgrade).map(|node| node.shared.clone()) {
                    tokio::spawn(super::own::tell_removed(session, shared));
                }
            } else if self.dropped(&peer) || self.blocked_peer(&peer) || peer.purpose == Purpose::Blobs && !self.member(&peer) {
                session.close(REVOKED, b"no longer a current device of this circle");
            }
        }
        let live: Vec<(Arc<Session>, bool)> = {
            let sessions = self.sessions.lock().expect("sessions");
            sessions.values().filter_map(|live| Some((live.session.upgrade()?, live.member))).collect()
        };
        for (session, member) in live {
            if self.blocked_peer(session.peer()) {
                session.close(REVOKED, b"no longer a current device of this circle");
                continue;
            }
            match (member, self.member(session.peer())) {
                (true, false) => session.close(REVOKED, b"no longer a current device of this circle"),
                (false, true) => {
                    if let Some(live) = self.sessions.lock().expect("sessions").get_mut(&session.remote())
                        && std::ptr::eq(live.session.as_ptr(), Arc::as_ptr(&session))
                    {
                        live.member = true;
                    }
                }
                _ => {}
            }
        }
    }

    pub(super) fn lists_after(&self, after: u64) -> Vec<DeviceList> {
        self.history.read().expect("history").iter().filter(|l| l.version() > after).cloned().collect()
    }

    pub(super) fn fill(&self, peer: &Peer, lists: Vec<DeviceList>) {
        let Some(presented) = &peer.list else { return };
        if self.own_behind(peer).is_some() {
            self.follow_own(presented, lists);
            return;
        }
        let between: Vec<DeviceList> =
            lists.into_iter().filter(|l| l.person() == presented.person() && l.version() < presented.version()).collect();
        let mut between = between;
        between.sort_by_key(DeviceList::version);
        self.change(|circle| {
            let Some(known) = circle.friend(&presented.person()).map(|f| f.list.version()) else { return };
            between.retain(|l| l.version() > known);
            circle.extend(presented, &between, now());
        });
    }

    pub(super) fn take(&self, peer: &Peer, wire: Wire) -> Option<Message> {
        let person = peer.person()?;
        let list = peer.list.clone()?;
        if self.circle.read().expect("circle").blocked(&person) {
            return None;
        }
        match wire {
            Wire::Request { name, ticket, half, recovery, reply } => {
                if self.circle.read().expect("circle").friend(&person).is_some() || !self.take_ticket(&ticket, person) {
                    return None;
                }
                let fresh = self.change(|circle| {
                    circle.asked_by(
                        person,
                        crate::circle::Asked { name: name.clone(), list, half, recovery, reply, ticket: Some(ticket) },
                        now(),
                    )
                });
                fresh.then_some(Message::Request { name })
            }
            Wire::Accept { name, finding, half, recovery } => {
                let rejoining = self.circle.read().expect("circle").rejoin_of(&person);
                if rejoining.is_some_and(|old| self.circle.read().expect("circle").moved_to(&old) != Some(person)) {
                    return None;
                }
                let (mine, shown_as, _) = self.change(|circle| circle.answered(&person, now()))?;
                self.change(|circle| {
                    circle.add(name.clone(), list, mine, Some(finding), Some(half));
                    circle.friend_recovery(&person, recovery);
                    circle.shown_as(&person, shown_as);
                });
                if let Some(node) = self.node.get().and_then(std::sync::Weak::upgrade) {
                    tokio::spawn(async move {
                        node.shared.tell_presence(|peer| peer.person() == Some(person)).await;
                        node.shared.tell_mail_entries(|peer| peer.person() == Some(person)).await;
                    });
                }
                Some(Message::Accept { name })
            }
            Wire::Rejoin { .. } | Wire::Group(_) | Wire::Pointers(_) | Wire::PointersWanted(_) => None,
            Wire::Notes(notes) => {
                let merged = self.own_device(peer) && self.change_if(|circle| circle.merge_notes(*notes, now()));
                merged.then_some(Message::Synced)
            }
            Wire::Mailboxes(offers) => {
                if self.circle.read().expect("circle").knows(&person, &peer.device) && offers.len() <= crate::mailbox::MAX_OFFERS {
                    self.change(|circle| {
                        if offers.is_empty() {
                            circle.mailboxes.offered.remove(&person);
                        } else {
                            circle.mailboxes.offered.insert(person, offers.clone());
                        }
                    });
                }
                None
            }
            Wire::Reach(urls) => {
                if self.member(peer) && urls.len() <= super::home::MAX_REACH {
                    let urls = urls.iter().filter_map(|(u, ms)| Some((u.parse().ok()?, *ms))).collect();
                    self.home.lock().expect("home").heard(peer.device.endpoint, urls);
                }
                None
            }
            Wire::ReceiveKey(key) => {
                if self.member(peer) {
                    self.change_if(|circle| circle.receive.learn(*key, &peer.device, now()));
                }
                None
            }
            Wire::Keys { finding, half, recovery } => {
                if self.circle.read().expect("circle").knows(&person, &peer.device) {
                    self.change_if(|circle| {
                        let learned = circle.learn_keys(&person, finding, half);
                        circle.friend_recovery(&person, recovery) || learned
                    });
                }
                None
            }
            Wire::Message(Message::Decline) => self.change(|circle| circle.answered(&person, now())).map(|_| Message::Decline),
            Wire::Message(Message::Remove) => {
                if !self.circle.read().expect("circle").knows(&person, &peer.device) {
                    return None;
                }
                let removed = self.change(|circle| {
                    let removed = circle.remove(&person);
                    if removed {
                        circle.rotate_finding();
                        circle.said_farewell(&person);
                    }
                    removed
                });
                removed.then_some(Message::Remove)
            }
            Wire::Item(_) | Wire::Took(_) | Wire::Bonds(_) | Wire::Names(_) | Wire::Colors(_) | Wire::BondsWanted(_) | Wire::Bonded(_) => {
                None
            }
            Wire::Hold { .. } => None,
            Wire::Sent(marks) => self.take_sent(peer, marks).then_some(Message::Reached),
            Wire::RoomAsk(_) => None,
            Wire::RoomAt(ask, host) => {
                self.room_answered(peer, ask, host);
                None
            }
            Wire::Seen(marks) => {
                if self.own_device(peer) {
                    self.take_seen(marks);
                }
                None
            }
            Wire::Holding(ids) => {
                let known = self.circle.read().expect("circle").knows(&person, &peer.device);
                (known && self.held_by_friend(person, &ids)).then_some(Message::Reached)
            }
            Wire::Drop(drops) => {
                if self.circle.read().expect("circle").knows(&person, &peer.device) {
                    self.take_drops(person, drops);
                }
                None
            }
            Wire::SeedWanted(_) | Wire::Seeded(_) => None,
            Wire::Push(targets) => {
                let targets: Vec<_> = targets.into_iter().filter(|t| t.valid()).take(crate::MAX_TARGETS).collect();
                let endpoint = peer.device.endpoint;
                if self.own_device(peer) {
                    let ours = self.local().list;
                    let new =
                        self.circle.read().expect("circle").own_push.get(&endpoint).map_or(!targets.is_empty(), |known| *known != targets);
                    if new {
                        self.change(|circle| circle.set_own_push(endpoint, targets, ours.as_ref()));
                    }
                } else if self.circle.read().expect("circle").knows(&person, &peer.device) {
                    let same = self
                        .circle
                        .read()
                        .expect("circle")
                        .friend(&person)
                        .is_some_and(|f| f.push.get(&endpoint).map_or(targets.is_empty(), |known| *known == targets));
                    if !same {
                        self.change(|circle| circle.set_push(&person, endpoint, targets));
                    }
                }
                None
            }
            Wire::Mail(entries) => {
                self.take_mail_entries(peer, person, entries);
                None
            }
            Wire::Followed(to) => {
                if self.circle.read().expect("circle").knows(&person, &peer.device) {
                    self.change(|circle| circle.rollover_followed(&person, &to));
                }
                None
            }
            Wire::Nothing
            | Wire::Lists(_)
            | Wire::ListsWanted { .. }
            | Wire::Letters(_)
            | Wire::LettersRead { .. }
            | Wire::Message(
                Message::Moved { .. }
                | Message::Request { .. }
                | Message::Accept { .. }
                | Message::Letter { .. }
                | Message::Direct { .. }
                | Message::Changed { .. }
                | Message::Read { .. }
                | Message::Moment { .. },
            ) => None,
            Wire::Message(own @ (Message::Presence(_) | Message::History { .. })) if self.own_device(peer) => Some(own),
            Wire::Message(Message::History { .. }) => None,
            Wire::Message(message) => self.circle.read().expect("circle").knows(&person, &peer.device).then_some(message),
            Wire::Rollover(rollover) => {
                let (statement, list) = *rollover;
                let moved = self.change(|circle| circle.roll_over(&statement, &list, now())).ok()?;
                Some(Message::Moved { from: statement.from().to_text(), to: moved.to_text() })
            }
        }
    }
}

pub(super) fn letter_ref(from: &EndpointId, number: u64) -> [u8; 16] {
    let mut hasher = blake3::Hasher::new_derive_key("burrow letter ref");
    hasher.update(from.as_bytes());
    hasher.update(&number.to_le_bytes());
    hasher.finalize().as_bytes()[..16].try_into().expect("16 bytes")
}
