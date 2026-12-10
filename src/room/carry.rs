use super::*;

impl Shared {
    pub(super) async fn carry(self: &Arc<Self>, session: Arc<Session>, link: u16) {
        tokio::spawn(super::watch::watch_link(session.clone(), link));
        let datagrams = async {
            while let Ok(packet) = session.read_datagram().await {
                self.packet(link, &packet);
            }
        };
        let uni = async {
            while let Ok(mut stream) = session.accept_uni().await {
                let (shared, session) = (self.clone(), session.clone());
                tokio::spawn(async move {
                    let Ok(Some(bytes)) = stream.recv().await else { return };
                    if bytes == [chat::UNI_CHAT] {
                        if !shared.hosting {
                            shared.read_chat(stream).await;
                        }
                        return;
                    }
                    if bytes.len() > 1 + 2 + MAX_DATAGRAM.max(MAX_CONTROL) || !matches!(stream.recv().await, Ok(None)) {
                        return;
                    }
                    match bytes.split_first() {
                        Some((&UNI_DATAGRAM, packet)) => shared.packet(link, packet),
                        Some((&UNI_CONTROL, rest)) => {
                            if let Some(Control::Say { text }) = crate::strict(rest) {
                                if shared.hosting {
                                    shared.hear(link, text);
                                }
                            } else if let Some(Control::Paths(paths)) = crate::strict(rest) {
                                if !shared.hosting && paths.len() < usize::from(EVERYONE) {
                                    *shared.host_paths.lock().expect("host paths") = paths;
                                }
                            } else if let Some(roster) = crate::strict(rest)
                                && !shared.hosting
                                && let Err(unproven) = shared.take_roster(roster, &session)
                            {
                                session.close(DENIED, unproven.reason());
                            }
                        }
                        _ => {}
                    }
                });
            }
        };
        let bi = async {
            while let Ok((send, mut receive)) = session.accept_bi().await {
                let shared = self.clone();
                tokio::spawn(async move {
                    let Ok(Some(first)) = receive.recv().await else { return };
                    match crate::strict(&first) {
                        Some(Control::Open { to }) if shared.hosting && to == HOST && !shared.ignores(link) => {
                            let _ = shared.streams.send((link, send, receive)).await;
                        }
                        Some(Control::Open { to }) if shared.hosting => {
                            let Some(other) = shared.session(to) else { return };
                            let Ok((mut out, back)) = other.open_bi().await else { return };
                            if out.send(&encode(&Control::Opened { from: link })).await.is_ok() {
                                tokio::join!(pipe(receive, out), pipe(back, send));
                            }
                        }
                        Some(Control::Opened { from }) if !shared.hosting && !shared.ignores(from) => {
                            let _ = shared.streams.send((from, send, receive)).await;
                        }
                        _ => {}
                    }
                });
            }
        };
        let paths = async {
            let mut paths = session.connection().paths_stream();
            let mut last = None;
            while let Some(list) = paths.next().await {
                let relayed = list.iter().find(|p| p.is_selected()).map(|p| p.is_relay());
                if let Some(relayed) = relayed
                    && Some(relayed) != last
                {
                    last = Some(relayed);
                    self.tell(RoomEvent::Path { slot: link, relayed });
                }
            }
        };
        tokio::join!(datagrams, uni, bi, paths);
    }

    fn packet(&self, link: u16, packet: &[u8]) {
        let Some((slot, data)) = packet.split_first_chunk::<2>() else { return };
        let slot = u16::from_be_bytes(*slot);
        if self.hosting {
            self.datagram(link, slot, data, Some(link));
        } else {
            self.datagram(slot, self.slot.load(Ordering::Relaxed), data, Some(HOST));
        }
    }
}
