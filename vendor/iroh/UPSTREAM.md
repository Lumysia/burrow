# Upstream

Vendored from `iroh` 1.6.0 (crates.io), https://github.com/n0-computer/iroh, used under the MIT licence (the crate is MIT OR Apache-2.0). Patched in through `[patch.crates-io]`; examples, tests and benches are left out.

Changes made here, each listed so they can be carried to a newer iroh by hand:

- Longer network checks, for links where a relay is one to four seconds away (mainland China, or a chained proxy): a probe gets 10 s instead of 3 (`net_report/defaults.rs`, `PROBES_TIMEOUT`), a whole report 12 s instead of 5 (`TIMEOUT`), and the socket waits 15 s instead of 10 for a report (`defaults.rs`, `NET_REPORT_TIMEOUT`). With the stock 3 s an HTTPS probe through a slow path (three round trips: proxy CONNECT, TLS, GET) never finishes, so a relay-only endpoint never gets a home relay. A report still ends as soon as enough relays have answered, so fast networks see no change.
- Upstream request to make the timeouts configurable, after which this vendor can go: https://github.com/n0-computer/iroh/issues/4759
- A relay connection gets 20 s instead of 10 to come up (`socket/transports/relay/actor.rs`, `CONNECT_TIMEOUT`).
- `Builder::relayed_upgrade_interval` (`endpoint.rs`, `socket.rs`, `socket/remote_map.rs`, `socket/remote_map/remote_state.rs`): while a remote has no direct path, holepunching is retried after this interval, doubling up to the regular `UPGRADE_INTERVAL` (60 s, still the default), and starting over at it after a network change. Stock iroh retries a relayed remote only once a minute. Proposed upstream on https://github.com/n0-computer/iroh/issues/4759.
