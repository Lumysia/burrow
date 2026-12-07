use super::*;

impl Node {
    pub(crate) async fn dial(&self, to: EndpointAddr, purpose: Purpose) -> Result<Session, Error> {
        let id = to.id;
        match self.dial_once(to, purpose).await {
            Ok(session) => Ok(session),
            Err(error) => match self.finding_for(&id) {
                Some(finding) if self.locate(&finding, &id).await => self.dial_once(id.into(), purpose).await,
                _ => Err(error),
            },
        }
    }

    pub(crate) fn lan_secrets(&self) -> Vec<[u8; 32]> {
        if self.own_list().is_none() {
            return Vec::new();
        }
        let circle = self.shared.circle.read().expect("circle");
        std::iter::once(circle.finding().secret).chain(circle.tickets(now())).chain(circle.replies()).collect()
    }

    pub(crate) fn lan_candidates(&self) -> Vec<(EndpointId, [u8; 32])> {
        let own: Vec<EndpointId> =
            self.own_list().map(|list| list.devices().iter().map(|e| e.device.endpoint).collect()).unwrap_or_default();
        let mut candidates: Vec<(EndpointId, [u8; 32])> =
            self.shared.invitations.lock().expect("invitations").iter().map(|(device, ticket)| (*device, *ticket)).collect();
        let circle = self.shared.circle.read().expect("circle");
        candidates.extend(own.into_iter().filter(|e| *e != self.id()).map(|e| (e, circle.finding().secret)));
        for (_, friend) in circle.friends() {
            if let Some(finding) = friend.finding {
                candidates.extend(friend.list.devices().iter().map(|e| (e.device.endpoint, finding.secret)));
            }
        }
        candidates
    }

    pub(super) fn finding_for(&self, endpoint: &EndpointId) -> Option<[u8; 32]> {
        let own = self.own_list().is_some_and(|list| list.find(endpoint).is_some());
        let circle = self.shared.circle.read().expect("circle");
        if own {
            return Some(circle.finding().secret);
        }
        let (person, friend) = circle.friends().find(|(_, f)| f.list.find(endpoint).is_some())?;
        friend.finding.map(|k| k.secret).or_else(|| circle.welcome_reply(person))
    }

    pub(super) async fn dial_once(&self, to: EndpointAddr, purpose: Purpose) -> Result<Session, Error> {
        let connection = tokio::time::timeout(CONNECT_TIME, self.endpoint.connect(to, ALPN))
            .await
            .map_err(|_| Error::Handshake("no answer".into()))??;
        let local = Local {
            ticket: self.shared.invitations.lock().expect("invitations").get(&connection.remote_id()).copied(),
            ..self.shared.local()
        };
        Session::dial(connection, &local, purpose).await
    }

    pub(crate) fn guard(&self, session: &Arc<Session>, list: Option<DeviceList>) -> bool {
        let peer = Peer { list: list.or_else(|| session.peer().list.clone()), ..session.peer().clone() };
        self.shared.serve(session, peer.clone());
        if self.shared.dropped(&peer) {
            session.close(REVOKED, b"no longer a current device of this circle");
            return false;
        }
        true
    }

    pub(crate) async fn dial_room(&self, to: impl Into<EndpointAddr>, room: Option<&RecordKey>) -> Result<Session, Error> {
        let config = QuicTransportConfig::builder()
            .keep_alive_interval(Duration::from_secs(1))
            .max_idle_timeout(Some(IdleTimeout::try_from(Duration::from_secs(15)).expect("15 s is a valid idle timeout")))
            .build();
        let options = ConnectOptions::new().with_transport_config(config);
        let to: EndpointAddr = to.into();
        let id = to.id;
        let connect = |to: EndpointAddr| {
            let options = options.clone();
            async move { Ok::<_, Error>(self.endpoint.connect_with_opts(to, ALPN, options).await?.await?) }
        };
        let connection = match connect(to).await {
            Ok(connection) => connection,
            Err(error) => match self.finding_for(&id) {
                Some(finding) if self.locate(&finding, &id).await => connect(id.into()).await?,
                _ => match room {
                    Some(room) if self.find_room(room).await == Some(id) => connect(id.into()).await?,
                    _ => return Err(error),
                },
            },
        };
        Session::dial(connection, &self.shared.local(), Purpose::Room).await
    }
}
