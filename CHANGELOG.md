# Changelog

Every release is a git tag. Breaking changes are marked **Breaking**, with what to do about them.

## Unreleased

Landed for 0.2:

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
- **Breaking** Invite links name the person and one of their devices, under the app's own scheme: `identity.invite(scheme:device:)`, read back with `readInvite(link:)`. `invitePlayer` and `playerFriendCode` become `readInvite` and `personFriendCode(id:)`.

## 0.1.1

- Profiles: `Message.profile(name:avatar:)` tells friends how a player looks, with an `Avatar` that is one of the app's animals by name or a picture by its hash. `Message.pictureAsk(hash:)` and `Message.picture(hash:bytes:)` fetch a picture from the friend who has it. `hashPicture(bytes:)` gives the hash (BLAKE3) and `maxPicture()` the largest picture, 64 KiB.
- A message may now be up to 65 KiB. 0.1.0 reads at most 4 KiB and does not know the new kinds, so it drops them, and it keeps working with everything else.

## 0.1.0

The library as NX2Apple Online 1.5.4.1 ships it, moved to its own repository with its history.

- The crate is `burrow`, the FFI module `BurrowFFI`, the Swift package and module `BurrowKit`. The types are `BurrowPlayer`, `BurrowNode`, `BurrowRecords`, `BurrowRoom`, `BurrowMessage`, `BurrowLetter`, `BurrowMember` and `BurrowError` (they were `P2p…` in `P2PKit`).
- `apple.sh` reads `BURROW_PROFILE` (it was `P2P_PROFILE`).
- The wire format is unchanged: ALPNs, record contexts and invite links still say `nx2a-online`, so 0.1 talks to the builds already out there.
