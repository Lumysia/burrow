# Changelog

Every release is a git tag. Breaking changes are marked **Breaking**, with what to do about them.

## Unreleased

- A device gives a friend an attachment only if the friend was sent it, sent it, or asked for the seeded item it belongs to; one's own devices may have anything. Before, any friend who knew a hash could fetch it.

- An item counts as delivered only when the device answers that it took it (new message kind 22), not when it was written; holders are told to drop an item only after that.

- Items: a commitment to the content key, so every recipient opens the same plaintext; wrap keys also bind the encapsulation and the recipient's endpoint; items come only from friends' or one's own devices, are dropped before any work if their id was already taken, and are refused when more than 45 days old or a day ahead. Item format changed.

- A new invite or finding secret is published at once, not at the next address change or hourly round. Every dial to one's own or a friend's device (catching up, deliveries, attachments) looks the address up on the DHT when it has none, so two devices started from saved state alone find each other.

- A device list names at most 16 devices with labels of at most 64 bytes, so it always fits one message. A room host's list goes to a guest only in the roster, after the guest proved the room secret, and list history only to friends and one's own devices. Joining a room looks the host up on the DHT like other dials. The address publisher refreshes on a fixed deadline. `burrow run` refuses a folder without its device key instead of making a new one.

- Seeding: a holder no longer grants the friend who hands it an item access to the hashes that item names, and gives an asking recipient only blobs it fetched from that sender for that item, never one it had from elsewhere. Held items count against the storage cap too.

- After a keeper handover both devices hold the same new keys: the old keeper's `Moved` carries its circle after the move, which the new keeper takes. A friend that follows a rollover sends its half to the new identity. `post` succeeds once the letter is kept, also when it waits for the friend's keys, so a retry is a second letter. A room session is registered for revocation before its last membership check.

- Fixes from the targeted re-check: the pair is derived from its halves on every use, so siblings never keep a stale one; after a rollover the new halves are made under the new identity's list; the finding secret goes only after a request is accepted; a local list that would not verify (17 devices, a 65-byte label) is refused before it is saved; one lock order; the daemon no longer saves in a loop and keeps forwarding a redelivered message; a guest leaves a room whose host was removed and room sessions are closed on revocation both ways; seed holders fetch only from the sender; a room dial looks the host up on any connection failure.

- Revocation now also closes room and attachment sessions of a removed device, and every change to the circle or the device list runs the same path (notify, close revoked sessions, sync own devices). A friend's newer list from a sibling is taken only if it follows the one held.

- Own devices: tombstones of ended friendships no longer expire, so a device back after months cannot restore a removed friend. A keeper's new list and its new keys are saved as one change. A device's list history is extended only when the newer list is taken. Sync parts split tombstones and moves under the size budget too. A device away from its siblings for over a week waits briefly for one before publishing its address.

- Linking: a new device gets the person's friendships and keys but none of the keeper's own letters, receipts, queues or push targets. A keeper handover is built from the list as it is once the device confirmed and fails ("link again") if the list changed before the move, so a removed device cannot come back with it. If the grant cannot be sent, the keeper takes the device off its list again.

- **Breaking** A stranger must show a live invite in the handshake (protocol 2, a proof bound to the connection) to be let in for friendship; without one it is refused before the listener's person and devices are shown. `request` with a dead or wrong ticket now throws. Device list history goes only to one's own devices and friends.

- **Breaking** A direct message counts as delivered only once the receiving app has kept it: call `node.confirm(ids:)` after storing `.direct` messages. Until then the sender keeps it queued and hands it over again, and the receiving node gives it to the app again, so nothing is lost to a crash between arrival and storage. The daemon confirms at once. Seeding is used only for devices an item could not be handed to. A received message is either pending or kept, never in between; when too many are pending, new ones are refused (and stay with their sender) until the app confirms. The daemon saves its state before it confirms.

- Fetches the node starts itself (held items, the daemon's prefetching) reserve their size under the storage cap before they start, at most four at once, so several at a time cannot overshoot it, and one bigger than the whole cap is refused.

- **Breaking** Saved state is one snapshot: `node.saved()` and `nextSaved()` give this device's list, the lists before it and the circle together (replacing `circle()` and `nextCircle()`), and `start(device:list:saved:…)` takes it back (`list` only on the first start). A list change now counts as a change. `ownList()` gives the node's list. `setList` throws unless the list follows the node's newest, so two changes made at once (two devices linked at the same time, or a list another device brought in) cannot overwrite each other; linking a device signs its list from the newest one and tries again if it moved. `BurrowJoined` gives `saved` instead of `circle`. The daemon keeps one `state` file instead of `list`, `history` and `circle`.

- A friend many list versions behind gets them in several messages under the size budget instead of one that was too big to read. A direct message whose item would not fit one message is refused when it is sent, rather than queued and never delivered.

- Letters are numbered and published per sending device, so two devices of one person no longer overwrite each other's letters or have one's dropped as already seen. The letter record key takes the sending device's endpoint id, and `LettersRead` (version 2) names the device it acknowledges.

- Roadmap: Tor, HTTP/3 mimicry beyond the `h3` ALPN, voice in rooms, public lobbies and holders who are not the recipient's friends are dropped; Nostr relays are the discovery fallback (design.md).

- A person's devices keep their friendships the same: a friend added or removed on one device, new keys, tickets and the finding secret reach the others when they meet or as it happens, through new message kinds 23 to 25. Before, a device only had the friends it was linked with, and kept a removed friend. Queues, pushes and letters stay per device.

- **Breaking (wire)** Removing a device gives every friend new keys. Each friendship's pair secret is derived from two halves, one per person, and only a person's own devices change their half or their finding secret, always at the version of the signed list that removed a device; friends take a half only up to the owner's list they verified, so a removed device's keys always lose and it cannot read what follows. `Request`, `Accept` and `Keys` carry the halves (version 3).

- Revocation: sessions with a device that leaves a friend's list or one's own, or with a removed friend, are closed at once, and removing a friendship, the finding secret, letters and blobs go only to devices that are current at that moment, not to whoever the session was opened with.

- **Breaking** Rooms: `join` returns only after the host has proven it knows the room's secret, on every reconnect too; nothing from the host is delivered and nothing is sent before that. A wrong secret now makes `join` throw instead of returning a room that ends at once.

- **Breaking** Before 1.0, saved state may not carry over between releases: a circle, item or record from an earlier release may not read, and apps start such a device fresh (link it again). A circle that does not read is an error, never an empty circle. Formats that leave a device now say their version: DHT records start with a format byte, a circle with its format, items are version 2, and the `link` capability is 2.

- Keeper handover: the new keeper makes the fresh root itself and the old keeper only countersigns the move, so the root never leaves the device that keeps it. The link messages changed (`Grant` no longer carries a root; new `Handover`; `Stored` carries the first list and the new identity's rollover signature). The app API is the same. api.md no longer says to keep `root()` on every device: it belongs on the keeper only.

- `burrow run` refuses to start when the circle, device list or history does not read, instead of starting empty and overwriting it; it saves and closes on SIGTERM as on SIGINT; its folder is kept readable by its owner only. always-on.md says the device reads its person's messages and keeps its keys unencrypted, and adds systemd hardening and a non-root Docker user.

- Push: names are resolved by the node and only public addresses are connected to, so a target name that resolves to a private address reaches nothing; more reserved ranges are refused (0/8, 198.18/15, 240/4, multicast, NAT64, 6to4, Teredo, site-local), and system proxies are not used. A person's own devices tell each other their push targets and wake each other like friends do.

- Seeding: held items live in the blob store instead of the circle, at most 64 items and 4 MiB of items per friend, and a friend who hands over many no longer pushes out other friends' items. A sender hands an item to at most three friends. design.md says what a holder learns once the recipient asks.

- Fetching an attachment, also for seeding and in the always-on device, stops once a friend sends more than the attachment says, and keeps nothing from a failed fetch. **Breaking** the storage cap defaults to 2 GiB (`storage: nil`); 0 means no limit. `fetchAttachment` into memory takes attachments up to 64 MiB.

- `burrow`, a program for an always-on device (home server, NAS, VPS): `burrow link <folder>` joins a person through the short code, `burrow run <folder>` stays online, delivers what the person's other devices could not, keeps items for friends and fetches attachments sent to the person. systemd and Docker in docs/always-on.md. `node.prefetchAttachment` (Rust) keeps an attachment without opening it.

- A person's other devices follow the keeper's list changes: the keeper also reaches them, and a device that meets one of its own with a newer list takes it once the chain between checks out. Before this, a device not reached by hand kept showing an old list that friends refused. `catchUp()` also reaches one's own devices.

- A person's devices cover for each other: every device that gets its own copy of a direct message also delivers it to the friend's devices it can reach, and attachments are also fetched from one's own other devices.

- Notifications: `node.setPush(targets:)` registers where friends wake this device (ntfy, Gotify, UnifiedPush or a webhook, public https only), friends learn it over their sessions, and a friend whose message cannot reach the device posts a content-free wake-up, at most every ten minutes. `node.catchUp()` reaches every friend so what waited comes in. New message kind 21.

- Seeding by mutual friends: a direct message that does not reach every device of its friend is handed, sealed, to the friends the sender is connected to, who keep it and its attachments under their own caps and expiry (`setSeeding(policy:)`), and give it to the recipient when they meet. Attachments can come from any friend who has them. New message kinds 17 to 20.

- Attachments of any size: `node.attachFile(path:name:mime:progress:)` encrypts a file as it reads it and keeps it, `sendDirect` takes up to 16 of them, and `fetchAttachmentTo(from:attachment:path:progress:)` gets one from the sender's devices over iroh-blobs, resuming where a stopped transfer left off, and decrypts it into a file. `attach(bytes:...)` and `fetchAttachment` do the same in memory. `forgetAttachment`, `storageUsed()` and `setStorageCap(cap:)` keep the store within what the app allows; over the cap, fetched attachments go oldest first. **Breaking** `BurrowNode.start` takes `data:` (a folder for attachments, nil keeps them in memory) and `storage:` (the cap), and `Settings` has both. New connection purpose `Blobs`.
- Direct messages: `node.sendDirect(person:text:replyTo:)` and `.direct(id:with:mine:sent:text:replyTo:)` messages. Each is a sealed item: encrypted for the friend's devices and this person's other ones, signed by the sending device inside the encryption, and kept for devices that are away until they are next met. New message kind 10 (Item).

## 0.2.0

- **Breaking** Burrow is licensed under the Mozilla Public License 2.0 from this release on. 0.1.0 and 0.1.1 stay MIT.
- **Breaking** A person and a device instead of a player. `BurrowIdentity` is the person: one 32-byte root kept on each of their devices (`root()`, `fromRoot(root:)`), written out as 24 recovery words (`recoveryPhrase()`, `fromRecoveryPhrase(phrase:)`), with an `id()` that is a hash of the identity key and a `friendCode()`. `BurrowDevice` is this device's own keys (`secret()`, `fromSecret(secret:)`, `endpoint()`), never shared. `BurrowPlayer` is gone. To migrate, a 0.1 player's secret becomes the root (`BurrowIdentity.fromRoot(root: player.secret())`) and the device gets new keys (`BurrowDevice.generate()`).
- **Breaking** `BurrowNode.start`, `BurrowRecords.openRoom`, `post` and `collect` take a `BurrowDevice`; the node also takes the person's `BurrowDeviceList` (`identity.firstList(device:label:)` makes the first one; keep `bytes()`, read back with `BurrowDeviceList.fromBytes`).
- **Breaking** Every connection between friends runs a post-quantum handshake first: suites offered and chosen with the transcript signed (no downgrade), X-Wing for the keys, ML-DSA-65 with Ed25519 signatures by each device, the person's device list shown and checked, capabilities exchanged. Streams and datagrams after it are sealed with ChaCha20-Poly1305 under its keys. A device that is not on its person's newest list is refused. One ALPN, `h3`; 0.1 and 0.2 do not talk to each other.
- **Breaking** The node keeps the friends: `start(device:list:circle:relays:)` takes the saved `circle()`, and friendship has its own calls (`request(person:device:name:)`, `accept`, `decline`, `remove`), with `send(person:message:)` for everything else and `friends()`. It checks that a device belongs to the person asked for, keeps each friend's newest device list (so a removed device stays refused after a restart), and only lets friends' messages through. `BurrowMessage.from` is a `BurrowPeer` (person and device).
- **Breaking** The identity's root lives only in the recovery phrase and on the keeper device. Device lists form a chain (version, the previous list's hash, the time issued); the keeper changes them with `removeDevice` and `renameDevice` and hands them to `node.setList`. `node.rollOver(from:to:)` moves a person to new keys, and friends get `.moved(person:)`.
- Messages travel in a versioned envelope (kind and version), so a kind or version a build does not know is skipped.
- The handshake shows a device's person only to a dialler that has proven itself and been let in, binds each transcript part separately, keys streams by their QUIC stream id, drops replayed datagrams, decodes strictly, and limits how many handshakes a source may start. Connections use the ALPN `h3`. ML-DSA comes from `aws-lc-rs`.
- **Breaking** Rooms are a plain API between members: `BurrowRoom.host(node:name:secret:)` and `join(node:host:name:secret:)`, slots (`slot()`, the host is 0, `roomEveryone()`), `sendDatagram(to:data:)`, `nextDatagram()`, `openStream(to:)`, `nextStream()` with `BurrowStream` (`send`, `receive`, `finish`), and `nextEvent()` for joins, drops, paths and the end. `BurrowMember` has `slot`, `person` and `device` instead of `id`. They run on the handshake, and guests prove they know the room's secret: `roomSecret(topic:passphrase:)` or `newRoomSecret()`. The virtual-LAN bridge (`address()`, `engineEnv()`) is gone: build it in the app on top of datagrams and streams, mapping LAN addresses to slots.
- **Breaking** DHT records are sealed pointers under keys that change daily: a device's addresses can only be found with its person's finding secret (in their invite link, and given to friends), so nobody walking the DHT can list who uses Burrow or read their addresses. iroh's own Mainline publishing is gone. `BurrowRecords` is gone too: `node.publishRoom(topic:passphrase:)` and `findRoom(topic:passphrase:)` replace `openRoom` and `findRoom`, and room records hold the host's address sealed.
- **Breaking** The mailbox is between friends: `node.post(person:body:)` and `node.collect()`, keyed by a secret the two share since they became friends. The old four-slot mailbox (X25519 sealing, Ed25519 signatures) is gone.
- **Breaking** Invites come from the node, `node.invite(scheme:)`, and carry the finding secret; `request(invite:name:)` takes the link. `identity.invite` is gone.
- Room hosts prove they know the room's secret too.
- **Breaking** Letters stay until read: a friend who is here gets them at once (`.letter(sent:body:)`), one who is away finds them on the DHT, where the sender keeps the last three unread ones republished until the friend acknowledges them. A letter is shown once, and up to 240 bytes long. DHT records are padded to one size, republished at varying intervals, with coarser sequence numbers.
- **Breaking** Invite links carry a seven-day ticket instead of the finding secret; the finding secret goes to a friend only after a request is accepted, and a new one is made and passed on whenever a friendship ends. `nextCircle()` gives every change to the circle to save. Unknown people and pending requests are capped.
- Device lists must always form an unbroken chain; a friend who missed some fetches the lists between from the device that shows a newer one. Moving the keeper role is a rollover to a fresh identity only the new keeper holds. A rollover keeps being offered to friends who were offline until each has it. `meeting.joined(node:)` applies what it receives.
- Adding a device: the new device offers a QR code or a short code (`offerLink`), the keeper finds it (`linkDevice`), both show four words to compare, and the keeper signs a list with the new device and hands it over with the friends (`confirm`), optionally moving the keeper role. `BurrowNode.start` takes `list: nil` for a device not yet part of a person, and `setCircle(circle:)`.
- **Breaking** Adding a device: the new device confirms the words too, and the keeper waits for that before it hands anything over (`joined` tells the keeper, so call it once the person has confirmed). Once one keeper has met, the new device lets no other in, and an offer ends after ten minutes. `roomSecret(topic:passphrase:)` throws instead of crashing.
- **Breaking** Moving the keeper role is safe against a lost connection: the keeper hands over the fresh identity first and moves the person to it only after the new device calls `meeting.stored(node:)`, and the new device only goes live once the keeper says it moved; until then `confirm` and `stored` can fail and nothing changes. A rollover counts as delivered once the friend answers that they followed it, and a removed friend is no longer waited on. Delete the old root and phrase on the old keeper after a handover. Rollovers queue up, so a friend who missed several follows them in order.
- A message sent again after a stalled connection is not shown twice, each device is dialled once at a time, and `nextCircle()` reports a change made while the previous circle was being saved. A device whose list is ahead of the kept chain joins rooms only once the lists between are in. Room records carry a version and room for a host signature.
- Connections are limited per source address as well as per device; friends and one's own devices have their own handshake pool, and strangers have 5 seconds to finish a handshake. Dialling gives up after 10 seconds, and a send that stalls on an old connection tries a fresh one. Room hosts drop a guest that sends no hello within 30 seconds and refuse one when the room is full. Tokens are compared in constant time.
- **Breaking** Invite links name the person and one of their devices, under the app's own scheme: `identity.invite(scheme:device:)`, read back with `readInvite(link:)`. `invitePlayer` and `playerFriendCode` become `readInvite` and `personFriendCode(id:)`.

## 0.1.1

- Profiles: `Message.profile(name:avatar:)` tells friends how a player looks, with an `Avatar` that is one of the app's animals by name or a picture by its hash. `Message.pictureAsk(hash:)` and `Message.picture(hash:bytes:)` fetch a picture from the friend who has it. `hashPicture(bytes:)` gives the hash (BLAKE3) and `maxPicture()` the largest picture, 64 KiB.
- A message may now be up to 65 KiB. 0.1.0 reads at most 4 KiB and does not know the new kinds, so it drops them, and it keeps working with everything else.

## 0.1.0

The library as NX2Apple Online 1.5.4.1 ships it, moved to its own repository with its history.

- The crate is `burrow`, the FFI module `BurrowFFI`, the Swift package and module `BurrowKit`. The types are `BurrowPlayer`, `BurrowNode`, `BurrowRecords`, `BurrowRoom`, `BurrowMessage`, `BurrowLetter`, `BurrowMember` and `BurrowError` (they were `P2p…` in `P2PKit`).
- `apple.sh` reads `BURROW_PROFILE` (it was `P2P_PROFILE`).
- The wire format is unchanged: ALPNs, record contexts and invite links still say `nx2a-online`, so 0.1 talks to the builds already out there.
