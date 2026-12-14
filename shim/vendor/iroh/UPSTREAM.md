# Upstream

`iroh` 1.7.0 from crates.io (https://github.com/n0-computer/iroh), MIT OR Apache-2.0, used by `shim/Cargo.toml` as a path dependency. Examples, tests, benches and dev-dependencies are left out.

Changes, so they can be carried to a newer iroh by hand:

- An HTTPS probe gets 10 s instead of 3 (`net_report/defaults.rs`, `HTTPS_PROBES_TIMEOUT`, used in `net_report/reportgen.rs`); QAD probes keep 3 s. A whole report gets 12 s instead of 5 (`TIMEOUT`), and the socket waits 15 s instead of 10 for one (`defaults.rs`, `NET_REPORT_TIMEOUT`). Through a proxy an HTTPS probe is three round trips over a slow path (CONNECT, TLS, GET) and never finished in 3 s, so a relay-only endpoint never got a home relay.
- While no recent report found a relay (`homeless()` in `net_report.rs`), the first relay to answer ends the QAD wait and the report, so it becomes home at once instead of after the slowest probe or the timeout; the next periodic report still moves home to a clearly faster relay. The early-end check also runs after QAD results that arrive during the report.
- A relay connection gets 20 s instead of 10 to come up (`socket/transports/relay/actor.rs`, `CONNECT_TIMEOUT`).

Drop this copy once iroh's streaming net-report lands (https://github.com/n0-computer/iroh/pull/4400) or its probe timeouts become settable (https://github.com/n0-computer/iroh/issues/4759).
