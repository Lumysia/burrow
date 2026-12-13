# Design decisions

Each line is a choice made in code and the reason for it. A newer choice replaces the line it supersedes.

## Libraries

| Need | Choice | Why |
|---|---|---|
| Cryptography | Adopt CryptoKit, through [swift-crypto](https://github.com/apple/swift-crypto) 5.2 | On Apple platforms swift-crypto re-exports CryptoKit; on Linux it is the same API over BoringSSL. Both have ML-DSA-65, X-Wing and HPKE with X-Wing, checked against the same vectors here. |
| Database | Adopt [GRDB](https://github.com/groue/GRDB.swift) 7.12 | Mature SQLite toolkit with WAL pools, observation and FTS5 on by default; runs on Linux (contributor-maintained there, so our Linux CI is the guard). SwiftData passed: Apple-only and too coarse for logs. |
| Wire and storage encoding | Adapt [SwiftCBOR](https://github.com/valpackett/SwiftCBOR) 0.7: its parser (depth limit, duplicate-key rejection) and writer (sorted keys, shortest forms), with our own Codable layer (`ItemEncoder`, `ItemDecoder`) over its `CBOR` items | CBOR is a standard (RFC 8949) and the library is actively maintained. Its own Codable decoder traps on an integer out of a field's range (a remote crash) and can't put sets in a fixed order, so the Codable layer is ours: checked conversions, sorted sets and non-string-keyed dictionaries. Decoding re-encodes and compares, so only the deterministic form is accepted. swift-protobuf passed: code generation and mapping layers for every type. |
| Wire shapes | Adopt CDDL (RFC 8610) in `docs/wire.cddl`, checked in CI with [anweiss/cddl](https://github.com/anweiss/cddl) 0.10 against one fixture per rule; a Swift test reads every fixture back exactly | The schema is the spec another implementation reads, and neither it nor the fixtures can drift from the code. Prose shape descriptions passed: they rot. |
| Hostile input | A libFuzzer target (`Sources/BurrowFuzz`) decodes every wire type and witnesses times; CI runs it for 60 s on Linux, seeded with the wire fixtures | `Wire.decode` is the one door for peer bytes. Checked: with the original integer trap put back it crashes within two minutes. Without `-DFUZZING` the same target replays files, for reproducing a crash anywhere. |
| Recovery phrase | Write our own BIP 39 encoder (`RecoveryPhrase`) over the standard English list | No maintained, widely used Swift BIP 39 package exists; the encoding is 40 lines and the checksum is CryptoKit's SHA-256. |
| Base32 for ids and friend codes | Write our own (Crockford alphabet) | A few lines; no dependency is worth it. |
| Locks | `Synchronization.Mutex` | In the standard library from Swift 6 on every platform we target. |

## Cryptography (suite 1)

| Choice | Why |
|---|---|
| Key derivation is HKDF-SHA256 with a framed purpose; digests are SHA-256 over the same framing | CryptoKit has no BLAKE3, which the Rust suite used. The Swift suite derives new keys from the same 32-byte root, so a converted account keeps its recovery phrase while every key and friend code changes, as planned for the one-time conversion. |
| The recovery phrase is BIP 39 of the 32-byte root | Same encoding as before, so an existing phrase still names the same root. |
| Hybrid signature: ML-DSA-65 and Ed25519 sign the same framed message; both must verify | Breaking one algorithm forges nothing. CryptoKit's Ed25519 is randomized and ML-DSA is hedged, so vectors check verification, not signature bytes. |
| Sealing to a device: HPKE base mode, `XWingMLKEM768X25519_SHA256_AES_GCM_256`, purpose in `info`, caller's additional data authenticated | The only X-Wing HPKE suite CryptoKit offers; the purpose keeps one kind of sealed data from opening as another. |
| Envelopes under a sender key: ChaCha20-Poly1305 with a random nonce | A key lives at most a day, far inside the random-nonce bound, and a resend after a crash can't reuse a nonce. |
| Every key, signature and sealed box carries its suite; `Suite.best(sharedWith:)` picks the highest common one | Algorithms can be replaced by adding a suite. |
| Each key type derives its own material from its seed under its own purpose (signing halves, X-Wing seed, envelope key) | A seed reused across key types never exposes one key's bytes through another. |
| Every purpose label lives in `Suite/Purposes.swift` and only BurrowCore can make one | Domain separation has one owner; another module asks for a label instead of inventing one that might collide. |

## Structure

| Choice | Why |
|---|---|
| Public API split by area into one protocol per owning work package, held by a plain `Burrow` class | Each interface has one owner at file level, and the fake and the real modules plug into the same slots. |
| Read models are concrete `@Observable` classes holding the display rules; engines push raw rows | The rules are written once, the fake doesn't copy them, and app screens see the real rules from day one. |
| App data is typed per merge rule (`LatestRecords`, `RecordSet`, `GrowingSet`, `PerDeviceRecords`, `MaximumRecords`, `StatusKind`, `MessageKind`) over one untyped engine | The type picks the merge rule, so an app can't ask for an operation its rule doesn't have, and the sync engine handles one shape. |
| Foundation is `package` access | Other modules use it; apps can't. |
| The store refuses a database whose schema fingerprint differs (`StoreError.differentSchema`) | No migrations before a release has users; a silent reset would lose data. |
| Secrets live in the Keychain (this device only, after first unlock, never synced) or in 0600 files under a 0700 folder | Files on Linux and for unsigned Mac builds, where the Keychain isn't usable. A Keychain write updates in place and adds only when nothing is there, and a file is written at 0600 and renamed over the old one, so an interrupted write never loses the key. |
| Friend rooms and public rooms are separate objects (`FriendRoom`, `PublicRoomHost`) over one `HostedRoom` | A friend room admits valid tickets by itself; a public room runs under a temporary identity from the start and asks the host each time, so one can't turn into the other. |
| Network server lists are edited by operations (`add`, `remove`, `restoreDefaults`), not by replacing settings | The rules (last relay stays, defaults marked, tokens in the secret store) live in one place. |
| Hybrid time is wall clock, counter and device; a time more than a day ahead is refused | Devices with wrong clocks still order changes, and a broken clock can't win every change forever. |
