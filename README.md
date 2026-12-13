# Burrow

A friends circle with no servers, as a Swift package. Each person is a key made on their own device, with several devices per person, and friends reach each other directly: friend requests, presence and profiles, messages with attachments, groups, moments and rooms for playing together, all end to end encrypted with post-quantum hybrid keys. Apps use it through one public API, and any app's own data rides along by registering its kinds.

Burrow started inside [NX2Apple Online](https://github.com/Lumysia/nx2apple-online) and lives on its own so any app can use it.

**Status:** being rebuilt in Swift. This version has the foundation (identifiers, the cipher suite, storage, the wire codec), the whole public API with its read models, and an in-memory implementation of that API for building app screens now. Networking, sync and the social parts land module by module. The earlier Rust implementation is on the [`rust`](https://github.com/Lumysia/burrow/tree/rust) branch (last release `v0.51.4`), and the two don't talk to each other.

## Use

```swift
.package(url: "https://github.com/Lumysia/burrow.git", branch: "main")
```

- `BurrowCore`: the public API. A `Burrow` has one area per job (`identity`, `friends`, `groups`, `conversations`, `moments`, `live`, `files`, `data`, `network`), an ordered `events()` stream, and observable read models (`ChatList`, `ConversationView`, `FriendDirectory`, `DeviceList`, `MomentFeed`, `HistoryStatus`) that screens bind to directly.
- `BurrowFake`: `FakeBurrow(.sample).burrow` is a working `Burrow` held in memory, with sample friends, groups and history, and controls to simulate what other people do (`receive`, `requestFriendship`, `setPresence`, `backfill`, ...).

Requires iOS 26 or macOS 26 (CryptoKit's ML-DSA and X-Wing) with Xcode 26, or Linux with Swift 6.4 for an always-on device.

## Docs

- [docs/design.md](docs/design.md): decisions and why.
- [docs/api.md](docs/api.md): contracts the signatures don't show.
- [docs/protocol.md](docs/protocol.md): wire facts.

## Licence

Mozilla Public License 2.0, see [LICENSE](LICENSE). Releases 0.1.0 and 0.1.1 were published under the MIT licence and stay under it; later versions are MPL-2.0.
