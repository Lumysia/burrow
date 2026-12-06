# Burrow

A friends circle with no servers. Each person is a key made on their own device, friends find and reach each other directly, and nothing of yours sits on someone's server. Rust core, Swift bindings for macOS and iOS.

Burrow started inside [NX2Apple Online](https://github.com/Lumysia/nx2apple-online), where it lets people play together and keep a friends list without an account. It lives on its own now so any app can use it.

**Status: early.** 0.2 brings people with several devices, a post-quantum handshake on every connection, sealed records on the DHT and rooms as a plain API. Direct messages with attachments come in 0.3, groups and posts in 0.4. The `burrow` command line client is described in [docs/cli.md](docs/cli.md). The plan is in [docs/design.md](docs/design.md), the wire format in [docs/protocol.md](docs/protocol.md). Breaking changes are listed in [CHANGELOG.md](CHANGELOG.md), and every release is a tag.

## What it does

- **A person, several devices.** A person is an identity key whose root lives in a recovery phrase and on one keeper device; each device has its own keys, listed in a device list the identity signs. Friends see one person. A new device joins by QR code or a short code, with four words to compare on both screens. Removing a device sticks, even after friends restart.
- **Post-quantum on every connection.** Right after QUIC connects, both sides run a handshake with ML-KEM-768 and X25519 (X-Wing) for the keys and ML-DSA-65 and Ed25519 signatures, over negotiated, versioned cipher suites that can't be pushed down. Messages, calls and room traffic after it are sealed again with those keys, so they stay private if elliptic curves fall. Attachments are sealed on their own and fetched over plain QUIC, where only the request (the blob's hash) is protected by QUIC's classical TLS.
- **Connections by key**, over [iroh](https://github.com/n0-computer/iroh): QUIC with hole punching, and a relay when punching fails. Relays only see encrypted traffic. You can name your own relays, or none.
- **Discovery that doesn't give people away.** Addresses go on the Mainline DHT, the public network BitTorrent uses, sealed and under keys that change every day and that only people with your invite or your friends can derive. Nobody walking the DHT can list who uses Burrow or read their addresses.
- **Friends**: requests, accept, decline, remove, presence, profiles with an avatar or a picture. Sent directly; short letters can wait on the DHT for a friend who is offline, readable only by the two of you.
- **Rooms**: a few people's devices sharing datagrams and streams through the one that hosts it, found by a topic and a passphrase or shared by link. Members prove they know the room's secret, and come back on their own after an outage.

## Layout

| Path | What |
| --- | --- |
| `src/` | The Rust crate `burrow` |
| `src/ffi/` | What the Swift bindings see (UniFFI) |
| `src/bin/burrow.rs` | `burrow`, an always-on device for a home server or VPS, see [docs/always-on.md](docs/always-on.md) |
| `tests/` | Tests on in-process endpoints and a local DHT testnet |
| `apple.sh` | Builds `apple/BurrowFFI.xcframework` and the Swift bindings for macOS, iOS and the Simulator |
| `apple/` | The Swift package `BurrowKit` |
| `docs/` | The design note, the wire format, the API overview and the always-on device |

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

let me = BurrowIdentity.generate()                 // keep me.root() in the Keychain, on this keeper device only
let device = BurrowDevice.generate()               // keep device.secret() in the Keychain, never synced
let list = me.firstList(device: device, label: "iPhone")
let node = try await BurrowNode.start(device: device, list: list, saved: nil, network: BurrowNetwork(), data: folder, storage: nil)   // a folder in Application Support
// keep node.saved() (and each node.nextSaved()); start with saved: it and list: nil from then on

// Someone's invite link (node.invite(scheme:) makes yours):
try await node.request(invite: link, name: "Sunny Otter")

// Messages from friends, and friendship messages, as they arrive:
while let incoming = await node.nextMessage() {
    print(incoming.from.person, incoming.message)
}
```

The whole surface is in [docs/api.md](docs/api.md).

## Licence

Mozilla Public License 2.0, see [LICENSE](LICENSE). Releases 0.1.0 and 0.1.1 were published under the MIT licence and stay under it; later versions are MPL-2.0.
