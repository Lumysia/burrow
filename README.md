# Burrow

A friends circle with no servers, as a Swift package. Each person is a key made on their own device, with several devices per person, and friends reach each other directly: friend requests, presence and profiles, messages with attachments, groups, moments and rooms for playing together, all end to end encrypted with post-quantum hybrid keys. Apps use it through one public API, and any app's own data rides along by registering its kinds.

Burrow started inside [NX2Apple Online](https://github.com/Lumysia/nx2apple-online) and lives on its own so any app can use it.

**Status:** rebuilt in Swift and working between devices: identities and devices, friends, chats, groups, moments, files, presence, rooms and offline delivery through mutual friends and mail, plus an in-memory implementation of the whole API for app screens and tests. The earlier Rust implementation is on the [`rust`](https://github.com/Lumysia/burrow/tree/rust) branch (last release `v0.51.4`), and the two don't talk to each other.

## Use

```swift
.package(url: "https://github.com/Lumysia/burrow.git", branch: "main")
```

- `BurrowCore`: the public API. A `Burrow` has one area per job (`identity`, `friends`, `groups`, `conversations`, `moments`, `live`, `files`, `data`, `network`), an ordered `events()` stream, and observable read models (`ChatList`, `ConversationView`, `FriendDirectory`, `DeviceList`, `MomentFeed`, `HistoryStatus`) that screens bind to directly.
- `BurrowAssembly`: `Burrow.open(_:)`, which opens the real Burrow from a folder (see Opening a Burrow below).
- `BurrowFake`: `FakeBurrow(.sample).burrow` is a working `Burrow` held in memory, with sample friends, groups and history, and controls to simulate what other people do (`receive`, `requestFriendship`, `setPresence`, `backfill`, ...).

Requires iOS 26 or macOS 26 (CryptoKit's ML-DSA and X-Wing) with Xcode 26, or Linux with Swift 6.4 for an always-on device. It also builds on Windows (x86_64) with Swift 6.4 and Visual Studio 2022; the Windows job in `.github/workflows/ci.yml` shows the SQLite it needs.

## Opening a Burrow

```swift
import BurrowAssembly
import BurrowCore

let configuration = BurrowConfiguration(
    folder: applicationSupport.appending(path: "Burrow"),
    secrets: .keychain(accessGroup: nil),
    identityName: "default",
    fileRoots: ["downloads": downloads]
)
switch try await Burrow.open(configuration) {
case .ready(let burrow):
    try await burrow.data.register(myKinds)
case .needsSetup(let setup):
    let new = try await setup.create(Profile(name: "Ana"), deviceName: "Ana's iPhone")
    show(new.recoveryPhrase)
}
```

`setup.link(deviceName:)` adds this device to an identity another device holds, and `setup.recover(_:deviceName:)` starts again from the recovery phrase. [docs/api.md](docs/api.md#opening) has the rest.

## Docs

- [docs/design.md](docs/design.md): decisions and why.
- [docs/api.md](docs/api.md): contracts the signatures don't show.
- [docs/protocol.md](docs/protocol.md): wire facts.

## Licence

Mozilla Public License 2.0, see [LICENSE](LICENSE). Releases 0.1.0 and 0.1.1 were published under the MIT licence and stay under it; later versions are MPL-2.0.
