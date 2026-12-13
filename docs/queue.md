# Queue

Known gaps, most likely to matter first.

- `KeychainSecrets` has no automated test: the data-protection keychain needs a signed app with a keychain access group, which `swift test` doesn't have. Check it in the first signed app build.
- There is no real `Burrow.open(_:)` yet; it arrives with the assembly once the network, sync and social modules exist. Until then apps open `FakeBurrow`.
- A handshake that fails on versions reports `ChannelError.unreachable`; apps need to tell "peer needs an update" from "this app needs one". Needs a `ChannelError` case from B1.
- The listener shows its hello to anyone whose claimed device its directory admits before any proof; binding the iroh endpoint id into the address records (B5) would let it check the endpoint first.
- Room links may want a 1 s keepalive (the old rooms used it) while ordinary links keep 5 s; iroh sets keepalive per endpoint, so this needs a per-connection transport setting.
- `BurrowTestNetwork` is package-only; apps get it as a product once `Burrow.open` exists.
- The `shim-v` release workflow has not run yet; the first tag exercises it.
- Every consumer of the package downloads the shim binary, even one that only uses `BurrowCore` and `BurrowFake` (SwiftPM needs every binary target of a used package). Moving the binary target into its own small package repo lets SwiftPM prune it for those consumers (checked with throwaway packages); worth doing if app CI time suffers.
- The headless Linux device needs `Burrow.open`, so it comes with the assembly; the network module itself already builds and runs headless on Linux (CI).
- Public-room announcements live on Nostr only; a DHT path needs a pointer format that fits 1000 bytes.
- Nostr reads are one-shot queries; a room list that updates live would want a subscription.
- Mail is fetched on demand; IMAP IDLE would let a device that stays up (the Mac, the Linux device) hear mail at once.
- `NetworkReport` has no copyable text form yet; the report's text belongs next to the public type.
