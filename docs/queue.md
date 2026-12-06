# Queue

Known gaps and rare issues, in no particular order.

- The listener's device keys (not its person) are still shown to any dialler that completes the KEM step.
- X-Wing comes from RustCrypto; move it to AWS-LC's verified ML-KEM once `aws-lc-rs` offers X-Wing or key generation from a seed.
- Fuzz the decoders: `Wire::decode`, `Message::decode`, the handshake's `Hello`, `Reply` and `Proof`, `LinkMessage`, the room's `Control` and `Circle::from_bytes`, one `cargo fuzz` target each.
- Room records signed by the host's device key, and guests that stick to the first host they met, so a member who knows the passphrase cannot take a room over.
- `cargo audit` flags heapless 0.7 (RUSTSEC-2026-0575 to 0581, fixed in 0.9.4). postcard 1.x needs heapless 0.7 and iroh uses postcard 1, so it goes away with postcard 2. postcard uses only `heapless::Vec` and `String`, none of the affected types.
- Networking must not wait on the app reading `nextMessage`: today a full 64-message buffer stalls every session that has a message to hand over, and peers reconnect. Keep incoming messages in storage (with the 0.4 app layer, which owns storage) or bound the buffer per message type and push back per type, so keys, lists and receipts always get through.
- Spam defence, after groups (design.md, Spam). No network-wide bans or default block lists. Invites: revoke one, single-use and limited-use invites, a rate limit on requests per invite. Groups: admins remove members, and a permission for who may add members. A local block list, synced across one's own devices, that refuses sessions, requests and group items from a person id. Later, opt-in: following a friend's block list.
- Direct UDP behind a SOCKS5 proxy (UDP ASSOCIATE) as an iroh custom transport, once iroh's custom transports are stable; until then a proxied node relays everything over TCP.
- Push wake-ups behind a proxy: the proxy resolves the target's name, so the public-address check only holds for addresses written as IPs; a name that resolves to the proxy's own private network is not refused.
- Nostr relays as the fallback discovery source: the same sealed pointers as events on public relays over 443, behind the discovery interface (design.md, Discovery).
