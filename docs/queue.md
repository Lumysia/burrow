# Queue

Known gaps and rare issues, in no particular order. Limits that are by design are in design.md, Threat model.

- The listener's device keys (not its person) are still shown to any dialler that completes the KEM step.
- X-Wing comes from RustCrypto; move it to AWS-LC's verified ML-KEM once `aws-lc-rs` offers X-Wing or key generation from a seed.
- Fuzz the decoders: `Wire::decode`, `Message::decode`, the handshake's `Hello`, `Reply` and `Proof`, `LinkMessage`, the room's `Control` and `Circle::from_bytes`, one `cargo fuzz` target each.
- Room records signed by the host's device key, and guests that stick to the first host they met, so a member who knows the passphrase cannot take a room over.
- `cargo audit` flags heapless 0.7 (RUSTSEC-2026-0575 to 0581, fixed in 0.9.4). postcard 1.x needs heapless 0.7 and iroh uses postcard 1, so it goes away with postcard 2. postcard uses only `heapless::Vec` and `String`, none of the affected types.
- Networking must not wait on the app reading `nextMessage`: the app layer drains it all the time, but a program on the node alone that stops reading still fills the 64-message buffer and stalls every session that has a message to hand over. Bound the buffer per message type and push back per type, so keys, lists and receipts always get through.
- A forgotten conversation (`forgetConversation`) comes back from another own device that still has it; `clearConversation` does not.
- The read receipts setting is per device.
- Opt-in following of a friend's block list, for people who want to share the work.
- Handshakes: the per-address limit (30 incoming in 60 s) also counts friends' and own devices, so devices behind one address can be refused right after a device list changes and everyone redials; the sender then waits for the next keep round (3 minutes, growing), and a short message goes out as a letter after 30 s. Count known devices apart from strangers.
- Two devices that dial each other at once keep two sessions: close the one dialled by the device with the higher endpoint id once both exist. Until then `Push`, which has no stamp, goes out on every open session; stamp it with the next wire change.
- Direct UDP behind a SOCKS5 proxy (UDP ASSOCIATE) as an iroh custom transport, once iroh's custom transports are stable; until then a proxied node relays everything over TCP.
- Groups: an entry's secret recipients are what its writer claims; a member who lies about them only breaks healing in its own group.
- Groups: an inviter demoted at the same time as it adds someone keeps that add (p2panda-auth's strong remove filters only removals and demotions of managers).
- Groups: an entry signed by a device the group does not know yet waits among at most 4,096 pending entries until the `Devices` change that names it arrives; junk from a member's device fills that space.
- Groups: the DHT path for group address records is not covered by a test (the tests run with the DHT off).
- Moments: the device that posted a friends moment passes reactions on; when that device is gone, reactions reach only the author's devices.
- Groups: a member that opened a removed person's concurrent post before the removal reached it keeps showing it; members that got the removal first never do (no retraction event yet).
- Groups: a `Moved` that starts at an identity the seat never held waits among the pending entries and stalls its writer's later operations; only that writer's own feed suffers.
- Groups: a recovered person comes back into a group only through a friend in it; with none, an admin adds them again.
- Groups: after a rollover every device that holds the chain writes its own `Moved` (each a group-secret rotation, tens of KB), O(members × devices) per group; gate it on one device with a short delay and a recheck.
- Groups: a device away for more than 30 days cannot read what was written more than 30 days before it came back (secrets and data entries are dropped after 30 days).
- Recovery: a direct message sent to a friend's old identity before the sender followed their recovery stays sealed to the old devices and is never delivered; it should be sealed again for the new devices when the sender follows the rollover.
- Linking: a keeper handover whose new device stops after the list names it keeper leaves that device in the list; the old keeper keeps the root and says so, and the device has to be removed by hand.
- CLI: attachments this device sent stay until `forget_attachment`, which the CLI does not offer yet.
- The CLI has no `forgetThisDevice` (delete the folder instead) and no `away` presence (the presence enum has none).
- DMs onto group logs, for forward secrecy: a conversation as a two-person group (stored DM items have none today; group secrets rotate daily and drop after 30 days). Needs first: group entries carried by the mailbox (letters) and held by mutual friends like items, and per-entry delivery receipts. Cost per friend pair: one DCGKA state (about 6 KB of prekeys per device, about 10 KB first 2SM message) and a sync round per meeting. About 3 to 5 days plus moving stored conversations.
- Lobby on the DHT: anyone who knows a topic can overwrite its 16 slots, so a vandal can hide listings there (Nostr still shows them). A topic with more than 16 open rooms at once shows only some of them on the DHT.
- Drop `vendor/iroh` once iroh's streaming net-report lands (draft: https://github.com/n0-computer/iroh/pull/4400) or its probe and report timeouts become settable (https://github.com/n0-computer/iroh/issues/4759), whichever is first; until then each iroh upgrade means carrying the patch over by hand.
- Friend code: no switch to stop being findable by code yet (a person with a name always publishes the card), and anyone who knows a code can overwrite that day's `code` record and hide the person until their next republish (45 minutes).
- A self-hosted relay for the mainland (Hong Kong or Japan, CN2 routes) was considered and declined on 2026-12-08 for now; the public relays and the DHT are to be made to work better there instead, direct IPv6 first.
- Mailboxes: no public list of volunteers yet (people pass links by hand); each device adds its own mailboxes (not synced across a person's devices); a volunteer without a data folder keeps held items in memory only.
- `tests/groups.rs` `group_messages_are_edited_and_deleted_by_their_author_also_for_a_member_who_was_away` timed out once in a full local run under load (0.34.0 branch) and passed alone three times; its 30 s event wait may be too tight on a busy machine.
- Own-state seeds are tagged from the person's finding secret; a device that was away while the finding secret rotated (a device removed) misses them until it meets an own device. A single snapshot part larger than an item (a friend with an enormous device list, or notes near their limits) is not sealed and travels only live.
- Seen in a field report (two own devices, one network, 13:14-13:57): the devices never overlapped online; one answered for under a minute, the other kept ending sessions on idle timeouts every few minutes. Apps should keep Burrow running in the background where the platform allows it.
- Rooms: a guest that meets the lines stream before the roster (a host older than 0.41.1) waits on it until the 30 s run out; it could set that stream aside and read it once the roster has proved the host.
