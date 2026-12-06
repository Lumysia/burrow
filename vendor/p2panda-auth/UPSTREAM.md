# Upstream

Vendored from `p2panda-auth` 0.8.2 (crates.io), https://github.com/p2panda/p2panda, used under the MIT licence (the crate is MIT OR Apache-2.0).

Changes made here, each listed so upstream fixes can be carried over by hand:

- `p2panda-core` is not a dependency. The `Author` and `OperationId` traits it took from there are defined in `core.rs`, as upstream defines them, with the same test implementations; the CBOR helpers its tests use come from `ciborium`.
- `extension.rs` (`GroupsExtensionArgs`) and `operation.rs` (`GroupsOperation`) are gone: they tie groups to p2panda's own operation headers, and Burrow carries group operations in its own items.
- `serde` is always a dependency, since `Author` requires it; the `serde` feature is kept for the derives that upstream puts behind it.
- `Conditions` has `may_add()` (false by default). A member with `Write` access whose conditions say `may_add` may add others with at most `Write` access and no conditions of their own (`group/crdt/state.rs`, `add`); upstream lets only `Manage` add. Burrow's "inviter" role is this.
- `GroupCrdtState` is `Clone` outside tests too, so a caller can check an operation on a copy.
- Formatted with rustfmt's defaults (`vendor/rustfmt.toml`), as upstream is.
