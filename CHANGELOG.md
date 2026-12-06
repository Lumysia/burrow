# Changelog

Every release is a git tag. Breaking changes are marked **Breaking**, with what to do about them.

## Unreleased

Planned for 0.2, all **Breaking**:

- A person has an identity key and each of their devices its own key, certified by the identity. `BurrowPlayer` becomes a person and a device.
- Every connection runs a post-quantum handshake (hybrid ML-KEM and X25519, hybrid ML-DSA and Ed25519 signatures) before anything else, and everything after it is encrypted with its keys. Peers that do not speak it are dropped, so 0.1 and 0.2 do not talk to each other.
- New wire identifiers (ALPNs, record contexts) under `burrow/`, and a versioned message envelope.
- Rooms get a plain datagram and stream API. The local virtual-LAN bridge (`address`, `engineEnv`) moves to the app that needs it.
- Invite links take the app's own scheme instead of `nx2a-online://`.

## 0.1.1

- Profiles: `Message.profile(name:avatar:)` tells friends how a player looks, with an `Avatar` that is one of the app's animals by name or a picture by its hash. `Message.pictureAsk(hash:)` and `Message.picture(hash:bytes:)` fetch a picture from the friend who has it. `hashPicture(bytes:)` gives the hash (BLAKE3) and `maxPicture()` the largest picture, 64 KiB.
- A message may now be up to 65 KiB. 0.1.0 reads at most 4 KiB and does not know the new kinds, so it drops them, and it keeps working with everything else.

## 0.1.0

The library as NX2Apple Online 1.5.4.1 ships it, moved to its own repository with its history.

- The crate is `burrow`, the FFI module `BurrowFFI`, the Swift package and module `BurrowKit`. The types are `BurrowPlayer`, `BurrowNode`, `BurrowRecords`, `BurrowRoom`, `BurrowMessage`, `BurrowLetter`, `BurrowMember` and `BurrowError` (they were `P2p…` in `P2PKit`).
- `apple.sh` reads `BURROW_PROFILE` (it was `P2P_PROFILE`).
- The wire format is unchanged: ALPNs, record contexts and invite links still say `nx2a-online`, so 0.1 talks to the builds already out there.
