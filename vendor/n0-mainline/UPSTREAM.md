# Upstream

Vendored from `n0-mainline` 0.8.1 (crates.io, git fe7c4a30), https://github.com/n0-computer/n0-mainline, used under the MIT licence (the crate is MIT OR Apache-2.0). Patched in through `[patch.crates-io]`; examples and benches are left out, along with the dev-dependencies only the examples used and the `homepage` field cargo warns about.

Changes made here, each listed so they can be carried to a newer n0-mainline by hand:

- A socket that fails every receive no longer turns the actor into a busy loop (`src/actor/socket.rs`, `KrpcSocket::recv_batch`). iOS reclaims the sockets of a suspended app, and every `recvmsg` on such a socket fails at once with "Socket is not connected" (os error 57). Stock 0.8.1 logs a warning and returns, and the actor loop asks again immediately: one core at 100% and hundreds of thousands of log lines a second. Now the first failure is logged once, and the socket is replaced with a new one on the same port after a pause of 1 s that doubles while the failure lasts, up to 30 s (`FIRST_REBIND_PAUSE`, `LONGEST_REBIND_PAUSE`). The pending rebind keeps its time across cancellation, since the actor's `select!` drops the receive every maintenance tick. Tests: `a_dead_socket_pauses_then_is_rebound_on_the_same_port`, `rebind_pauses_double_up_to_a_limit`.
- Upstream pull request with the same change, after which this vendor can go: to be linked here once opened.
