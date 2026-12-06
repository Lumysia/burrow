# Changelog

Every release is a git tag. Breaking changes are marked **Breaking**, with what to do about them.

## Unreleased

Landed for 0.2:

- **Breaking** A person and a device instead of a player. `BurrowIdentity` is the person: one 32-byte root kept on each of their devices (`root()`, `fromRoot(root:)`), written out as 24 recovery words (`recoveryPhrase()`, `fromRecoveryPhrase(phrase:)`), with an `id()` that is a hash of the identity key and a `friendCode()`. `BurrowDevice` is this device's own keys (`secret()`, `fromSecret(secret:)`, `endpoint()`), never shared. `BurrowPlayer` is gone. To migrate, a 0.1 player's secret becomes the root (`BurrowIdentity.fromRoot(root: player.secret())`) and the device gets new keys (`BurrowDevice.generate()`).
- **Breaking** `BurrowNode.start`, `BurrowRecords.openRoom`, `post` and `collect` take a `BurrowDevice`; the node also takes the person's `BurrowDeviceList` (`identity.firstList(device:label:)` makes the first one; keep `bytes()`, read back with `BurrowDeviceList.fromBytes`).
- **Breaking** Every connection between friends runs a post-quantum handshake first: suites offered and chosen with the transcript signed (no downgrade), X-Wing for the keys, ML-DSA-65 with Ed25519 signatures by each device, the person's device list shown and checked, capabilities exchanged. Streams and datagrams after it are sealed with ChaCha20-Poly1305 under its keys. A device that is not on its person's newest list is refused. One ALPN, `burrow/1`; 0.1 and 0.2 do not talk to each other.
- **Breaking** `send(to:message:)` gives back a `BurrowPeer` (person and device), and `BurrowMessage.from` is one.
- Messages travel in a versioned envelope (kind and version), so a kind or version a build does not know is skipped.
- **Breaking** Invite links name the person and one of their devices, under the app's own scheme: `identity.invite(scheme:device:)`, read back with `readInvite(link:)`. `invitePlayer` and `playerFriendCode` become `readInvite` and `personFriendCode(id:)`.

Still planned for 0.2, all **Breaking**:

- Device lists signed by the identity, adding a device by QR code or short code with words to compare, and new identity keys by a statement both keys sign (in the crate, not yet in the Swift API).
- Rooms on the handshake too, and record contexts under `burrow`.
- Rooms get a plain datagram and stream API. The local virtual-LAN bridge (`address`, `engineEnv`) moves to the app that needs it.

## 0.1.1

- Profiles: `Message.profile(name:avatar:)` tells friends how a player looks, with an `Avatar` that is one of the app's animals by name or a picture by its hash. `Message.pictureAsk(hash:)` and `Message.picture(hash:bytes:)` fetch a picture from the friend who has it. `hashPicture(bytes:)` gives the hash (BLAKE3) and `maxPicture()` the largest picture, 64 KiB.
- A message may now be up to 65 KiB. 0.1.0 reads at most 4 KiB and does not know the new kinds, so it drops them, and it keeps working with everything else.

## 0.1.0

The library as NX2Apple Online 1.5.4.1 ships it, moved to its own repository with its history.

- The crate is `burrow`, the FFI module `BurrowFFI`, the Swift package and module `BurrowKit`. The types are `BurrowPlayer`, `BurrowNode`, `BurrowRecords`, `BurrowRoom`, `BurrowMessage`, `BurrowLetter`, `BurrowMember` and `BurrowError` (they were `P2p…` in `P2PKit`).
- `apple.sh` reads `BURROW_PROFILE` (it was `P2P_PROFILE`).
- The wire format is unchanged: ALPNs, record contexts and invite links still say `nx2a-online`, so 0.1 talks to the builds already out there.
