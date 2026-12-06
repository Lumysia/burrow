# Queue

Known gaps and rare issues, in no particular order.

- The listener's device keys (not its person) are still shown to any dialler that completes the KEM step.
- X-Wing comes from RustCrypto; move it to AWS-LC's verified ML-KEM once `aws-lc-rs` offers X-Wing or key generation from a seed.
- Fuzz the decoders: `Wire::decode`, `Message::decode`, the handshake's `Hello`, `Reply` and `Proof`, `LinkMessage`, the room's `Control` and `Circle::from_bytes`, one `cargo fuzz` target each.
- Room records signed by the host's device key, and guests that stick to the first host they met, so a member who knows the passphrase cannot take a room over.
- `cargo audit` flags heapless 0.7 (RUSTSEC-2026-0575 to 0581, fixed in 0.9.4). postcard 1.x needs heapless 0.7 and iroh uses postcard 1, so it goes away with postcard 2. postcard uses only `heapless::Vec` and `String`, none of the affected types.
- Networking must not wait on the app reading `nextMessage`: the app layer drains it all the time, but a program on the node alone that stops reading still fills the 64-message buffer and stalls every session that has a message to hand over. Bound the buffer per message type and push back per type, so keys, lists and receipts always get through.
- A person's own profile is kept per device: setting it on one device does not reach the person's other devices. It belongs in the person-wide state the devices share.
- The app layer's inbox is per device too: a message sent before a device was linked is not on it, and read marks do not sync.
- Spam defence, after groups (design.md, Spam). No network-wide bans or default block lists. Invites: revoke one, single-use and limited-use invites, a rate limit on requests per invite. Groups: admins remove members, and a permission for who may add members. A local block list, synced across one's own devices, that refuses sessions, requests and group items from a person id. Later, opt-in: following a friend's block list.
- Direct UDP behind a SOCKS5 proxy (UDP ASSOCIATE) as an iroh custom transport, once iroh's custom transports are stable; until then a proxied node relays everything over TCP.
- Nostr relays as the fallback discovery source: the same sealed pointers as events on public relays over 443, behind the discovery interface (design.md, Discovery).
