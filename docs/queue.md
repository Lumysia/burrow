# Queue

Known gaps and rare issues, in no particular order.

- The listener's device keys (not its person) are still shown to any dialler that completes the KEM step.
- X-Wing comes from RustCrypto; move it to AWS-LC's verified ML-KEM once `aws-lc-rs` offers X-Wing or key generation from a seed.
- Fuzz the decoders: `Wire::decode`, `Message::decode`, the handshake's `Hello`, `Reply` and `Proof`, `LinkMessage`, the room's `Control` and `Circle::from_bytes`, one `cargo fuzz` target each.
- Room records signed by the host's device key, and guests that stick to the first host they met, so a member who knows the passphrase cannot take a room over.
- Attachments are sealed and opened in memory, so they stop at 64 MiB; stream them chunk by chunk from and to files.
- Attachments stay in the store for good; drop them when every message that names them is gone, and add a size cap.
