# Burrow

A friends circle with no servers. Each person is a key made on their own device, friends find and reach each other directly, and nothing of yours sits on someone's server. Rust core, Swift bindings for macOS and iOS.

Burrow started inside [NX2Apple Online](https://github.com/Lumysia/nx2apple-online), where it lets people play together and keep a friends list without an account. It lives on its own now so any app can use it.

**Status: early.** Version 0.1 is what NX2Apple Online ships today: players as keys, direct messages between friends, an offline mailbox on the DHT, and rooms. The next versions bring several devices per person, a post-quantum layer on every connection, groups, direct messages and posts. The plan is in [docs/design.md](docs/design.md). Breaking changes are listed in [CHANGELOG.md](CHANGELOG.md), and every release is a tag.

## What it does today

- **A player is a key pair.** Nothing is registered anywhere. An invite link carries the whole public key, so adding someone from a link is safe. A short friend code, made from a hash of the key, is for recognising someone at a glance.
- **Connections by key**, over [iroh](https://github.com/n0-computer/iroh): QUIC with hole punching, and a relay when punching fails. The relay only ever sees encrypted traffic. You can name your own relays, or none.
- **Discovery on the Mainline DHT**, the public network BitTorrent uses, through signed records. No server of ours.
- **Messages between friends**: friend requests, accept, decline, remove, presence. Sent directly when the other side is online.
- **A mailbox** for someone who is offline: a few DHT slots derived from their key, holding letters sealed to them and signed by the sender, kept for a few days.
- **Rooms**: found by a topic and a passphrase (the DHT key is derived from both with Argon2id), hosted by one member who forwards datagrams and streams between the others. Members come back on their own after an outage.

## Layout

| Path | What |
| --- | --- |
| `src/` | The Rust crate `burrow` |
| `src/ffi.rs` | What the Swift bindings see (uniffi) |
| `tests/` | Tests on in-process endpoints and a local DHT testnet |
| `apple.sh` | Builds `apple/BurrowFFI.xcframework` and the Swift bindings for macOS, iOS and the Simulator |
| `apple/` | The Swift package `BurrowKit` |
| `docs/` | The design note and the API overview |

## Build

Rust (stable, edition 2024) for the crate:

```sh
cargo test
```

On a Mac with Xcode and rustup, for Apple platforms:

```sh
./apple.sh                         # release build; BURROW_PROFILE=ci is faster and bigger, for tests
swift test --package-path apple
```

`apple.sh` writes `apple/BurrowFFI.xcframework` (dynamic frameworks for macOS arm64, iOS arm64 and the arm64 Simulator) and `apple/Sources/BurrowKit/burrow.swift`. Neither is committed.

## Use it from Swift

Add the package by path after running `apple.sh`:

```swift
.package(path: "../burrow/apple")
// and in the target:
.product(name: "BurrowKit", package: "BurrowKit")
```

Then:

```swift
import BurrowKit

let me = BurrowPlayer.generate()              // keep me.secret() in the Keychain, BurrowPlayer.fromSecret(secret:) reads it back
let node = try await BurrowNode.start(player: me, relays: nil)   // nil: n0's public relays, []: none
let records = try await BurrowRecords.start()

// Someone's invite link names their key:
if let friend = invitePlayer(link: link) {
    try await node.send(to: friend, message: .request(name: "Sunny Otter"))
}

// Messages from others, as they arrive:
while let incoming = await node.nextMessage() {
    print(incoming.from, incoming.message)
}

// Letters left while this player was offline:
for letter in await records.collect(me: me) { /* letter.from, letter.sent, letter.body */ }
```

The whole surface is in [docs/api.md](docs/api.md).

## Licence

Mozilla Public License 2.0, see [LICENSE](LICENSE). Releases 0.1.0 and 0.1.1 were published under the MIT licence and stay under it; later versions are MPL-2.0.
