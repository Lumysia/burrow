# Upstream

Vendored from `p2panda-encryption` 0.8.2 (crates.io), https://github.com/p2panda/p2panda, used under the MIT licence (the crate is MIT OR Apache-2.0).

Changes made here, each listed so upstream fixes can be carried over by hand:

- `p2panda-core` is not a dependency: CBOR encoding comes from a local `cbor` module over `ciborium`, and the trait implementations for `p2panda_core` types are gone.
- The classical primitives are replaced by Burrow's hybrid suite (`burrow-suite`), behind the upstream names so the rest of the crate and its tests read as before:
  - `crypto/keys.rs`: a key pair is an X-Wing KEM key and a hybrid signing key (ML-DSA-65 and Ed25519). `SecretKey::from_seeds` takes the two 32-byte seeds, so a Burrow device's own keys are its group identity; `SecretKey::from_bytes([u8; 32])` derives both from one secret, as upstream's tests expect. `PublicKey` is no longer `Copy`; its `as_bytes()` is a 32-byte digest of both keys, which is what DCGKA binds into its derivations. `crypto/x25519.rs` re-exports these.
  - `crypto/signature.rs`: hybrid signatures in place of XEdDSA; `crypto/xeddsa.rs` re-exports them under the old names.
  - `crypto/seal.rs`: X-Wing and ChaCha20-Poly1305 in place of HPKE, with the recipient's public key and the encapsulation bound into the key derivation; `crypto/hpke.rs` re-exports it under the old names.
  - `two_party/sc_ake.rs` replaces `two_party/x3dh.rs`: the SC-AKE of Hashimoto, Katsumata, Kwiatkowski and Prest, as described in Burrow's `docs/protocol.md` (Groups) and `docs/design.md` (Groups).
  - Dependencies `x25519-dalek`, `curve25519-dalek` and `hpke-rs*` are gone.
- Tests: the seven tests of the replaced primitives (X25519 agreement, XEdDSA, HPKE, X3DH) are replaced by five for the new ones. The unit tests of `key_bundle`, `prekey` and `two_party` clone keys where they relied on `Copy`. Every other test, including all DCGKA, message scheme and data scheme tests, is unchanged and passes.
- `message_scheme/message.rs`: application messages are key-committing (ePrint 2026/240). The ciphertext starts with `derive(suite, "group key commitment", [key, nonce])`, which is also the AEAD's associated data, and decryption refuses a ciphertext whose commitment does not match its key; one test added. `data_scheme/data.rs` does the same for group data, with `"group data commitment"` over the group secret and nonce; one test added.
- `key_bundle/prekey.rs`: a prekey is signed together with its lifetime (`PreKey::signed_bytes`), and bundles verify that; upstream signs the key alone. One upstream test signs through it.
- `GroupSecret::as_bytes` is public, so Burrow can derive group-scoped keys (address records, membership tokens) from a group secret.
- `DcgkaState` (data scheme), `TwoPartyState` and `SecretBundleState` are `Clone` outside tests too, so a caller can try a step and keep its state when the step fails.
- Formatted with rustfmt's defaults (`vendor/rustfmt.toml`), as upstream is.
- Crate-level `allow` for `clippy::result_large_err`, `large_enum_variant` and `module_inception`: the hybrid keys make upstream's error and message enums large, and boxing them would rewrite much of upstream.
