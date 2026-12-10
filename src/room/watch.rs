use std::time::{Duration, Instant};

use iroh::TransportAddr;

use crate::session::Session;

const LOOK_EVERY: Duration = Duration::from_secs(1);
const QUIET_AFTER: Duration = Duration::from_secs(3);
const SUMMARY_EVERY: Duration = Duration::from_secs(30);

fn path(session: &Session) -> Option<(String, Option<u64>)> {
    let connection = session.connection();
    let paths = connection.paths();
    let selected = paths.iter().find(|p| p.is_selected())?;
    let way = match selected.remote_addr() {
        TransportAddr::Relay(url) => format!("relay {}", url.host_str().unwrap_or_default().trim_end_matches('.')),
        _ => "direct".to_string(),
    };
    Some((way, Some(selected.rtt().as_millis() as u64)))
}

pub(super) async fn watch_link(session: std::sync::Arc<Session>, slot: u16) {
    let remote = session.remote().fmt_short().to_string();
    let started = Instant::now();
    let mut way: Option<String> = None;
    let mut received = session.connection().stats().udp_rx.datagrams;
    let mut heard = Instant::now();
    let mut quiet = false;
    let mut summed = Instant::now();
    loop {
        if let Some(reason) = session.connection().close_reason() {
            tracing::debug!(target: "burrow", %remote, slot, ?reason, after_s = started.elapsed().as_secs(), quiet_s = heard.elapsed().as_secs(), "a room link closed");
            return;
        }
        let now_received = session.connection().stats().udp_rx.datagrams;
        if now_received != received {
            received = now_received;
            if quiet {
                tracing::debug!(target: "burrow", %remote, slot, gap_ms = heard.elapsed().as_millis() as u64, "a room link is heard again");
                quiet = false;
            }
            heard = Instant::now();
        } else if !quiet && heard.elapsed() >= QUIET_AFTER {
            quiet = true;
            tracing::debug!(target: "burrow", %remote, slot, path = ?way, "a room link went quiet");
        }
        let now_path = path(&session);
        if let Some((now_way, rtt_ms)) = &now_path
            && way.as_deref() != Some(now_way.as_str())
        {
            tracing::debug!(target: "burrow", %remote, slot, from = ?way, to = %now_way, ?rtt_ms, "a room link changed path");
            way = Some(now_way.clone());
        }
        if summed.elapsed() >= SUMMARY_EVERY {
            summed = Instant::now();
            let rtt_ms = now_path.and_then(|(_, rtt)| rtt);
            tracing::debug!(target: "burrow", %remote, slot, path = ?way, ?rtt_ms, heard_ms = heard.elapsed().as_millis() as u64, "a room link");
        }
        tokio::time::sleep(LOOK_EVERY).await;
    }
}
