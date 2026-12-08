use super::*;

type Published = (EndpointAddr, Vec<[u8; 32]>, Vec<EndpointId>, super::code::Shown);

pub(super) async fn publish(endpoint: Endpoint, shared: Arc<Shared>) {
    while shared.node.get().is_none() {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let siblings = shared.local().list.is_some_and(|list| list.devices().len() > 1);
    let away = shared.circle.read().expect("circle").away_long(now());
    if siblings && away {
        let mut settled = shared.settled.subscribe();
        let _ = tokio::time::timeout(SETTLE_TIME, settled.wait_for(|done| *done)).await;
    }
    let mut addresses = endpoint.watch_addr().stream();
    let mut circle = shared.changes.subscribe();
    let mut grouped = shared.groups.subscribe();
    let mut last: Option<Published> = None;
    let mut refresh = tokio::time::Instant::now() + jittered(REPUBLISH);
    loop {
        if tokio::time::Instant::now() >= refresh {
            last = None;
            refresh = tokio::time::Instant::now() + jittered(REPUBLISH);
        }
        let records = shared.node.get().and_then(std::sync::Weak::upgrade).and_then(|node| node.records());
        let addr = endpoint.addr();
        let (secrets, tickets) = {
            let circle = shared.circle.read().expect("circle");
            let tickets = circle.tickets(now());
            let secrets: Vec<[u8; 32]> = std::iter::once(circle.finding().secret)
                .chain(tickets.iter().copied())
                .chain(circle.replies())
                .chain(shared.groups.addresses())
                .collect();
            (secrets, tickets)
        };
        let devices: Vec<EndpointId> =
            shared.local().list.map(|list| list.devices().iter().map(|e| e.device.endpoint).collect()).unwrap_or_default();
        let shown = super::code::shown(&shared);
        let current = (addr.clone(), secrets.clone(), devices.clone(), shown.clone());
        let joining = shared.circle.read().expect("circle").is_joining();
        if let Some(records) = &records
            && !joining
            && !addr.addrs.is_empty()
            && last.as_ref() != Some(&current)
        {
            let mut published = true;
            for secret in &secrets {
                published &= records.publish_address(secret, &addr).await.is_ok();
            }
            for ticket in &tickets {
                published &= records.publish_door(ticket, &devices).await.is_ok();
            }
            published &= super::code::publish_card(&endpoint, records, &shared, &shown).await;
            if published {
                last = Some(current);
            }
        }
        tokio::select! {
            changed = addresses.next() => {
                if changed.is_none() {
                    return;
                }
            }
            changed = circle.changed() => {
                if changed.is_err() {
                    return;
                }
            }
            changed = grouped.changed() => {
                if changed.is_err() {
                    return;
                }
            }
            _ = tokio::time::sleep_until(refresh) => {}
            _ = shared.reboard.notified() => last = None,
        }
    }
}

pub(super) async fn upkeep(node: std::sync::Weak<Node>) {
    loop {
        tokio::time::sleep(jittered(REPUBLISH)).await;
        let Some(node) = node.upgrade() else { return };
        node.rotate_receive_key().await;
        let waiting = node.shared.circle.read().expect("circle").waiting_for_rollover();
        for person in waiting {
            let _ = node.reach(&person).await;
        }
        node.flush_all().await;
        node.tend_mailboxes().await;
        node.announce_recoveries().await;
        node.prune_seeds().await;
        let outboxes = node.shared.circle.read().expect("circle").outboxes();
        if let Some(records) = &node.records() {
            for (_, pair, letters) in outboxes {
                let _ = records.post(&pair, &node.id(), &letters).await;
            }
        }
    }
}

pub(super) async fn owed(node: std::sync::Weak<Node>) {
    loop {
        tokio::time::sleep(jittered(OWED_RETRY)).await;
        let Some(node) = node.upgrade() else { return };
        let owing = {
            let circle = node.shared.circle.read().expect("circle");
            !circle.farewells().is_empty() || !circle.welcomes().is_empty()
        };
        if owing {
            node.say_owed().await;
        }
    }
}

pub(crate) fn jittered(base: Duration) -> Duration {
    let spread = base.as_millis() as u64 / 5;
    let offset = u64::from_le_bytes(crate::suite::random()) % (2 * spread + 1);
    (base + Duration::from_millis(offset)).saturating_sub(Duration::from_millis(spread))
}
