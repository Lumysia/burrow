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

## Network

| Choice | Why |
|---|---|
| A Rust shim (`shim/`) over iroh 1.7, bound through [UniFFI](https://github.com/mozilla/uniffi-rs) 0.33, instead of iroh-ffi | iroh-ffi trails iroh and lacks proxies, transport tuning, turning off address publishing, the TLS exporter and the boards. The shim moves bytes only; handshake, link rules and everything about people are Swift. UniFFI generates async bindings with typed errors, so no hand-written unsafe glue; its Swift (`Sources/BurrowShim/BurrowShim.swift`) is generated by `shim/build.sh` and checked in. |
| The shim ships as one static library: an xcframework on Apple platforms, an [SE-0482](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0482-swiftpm-static-library-binary-target-non-apple-platforms.md) static-library artifact bundle on Linux | One Rust build per platform, no Rust toolchain for anyone who uses a release; SwiftPM links both natively. |
| `Package.swift` uses the pinned `shim-v*` release (URL and checksum) and the local `shim/build` output when `BURROW_SHIM=source`; CI always builds from source | SwiftPM wants the binary for any build of the package, so consumers need a published one; CI tests the shim in the tree. Any change to `shim/`, a Dependabot crate bump included (iroh and iroh-relay come as one weekly group), bumps `shim/Cargo.toml`'s version; before that pull request merges, a `shim-v<version>` tag on its shim commit makes the release workflow build and publish both binaries, and the same pull request pins the new URL and checksums, so `main` never carries bindings that don't match its binary. |
| UniFFI's Swift async calls can't be cancelled, so every wait on the shim ends by closing what it waits on (connection, stream, endpoint) | A cancelled Swift task would otherwise hang until Rust returns. Deadlines close the connection. |
| Endpoints accept only X25519MLKEM768 | iroh applies one TLS provider to peers, relays and HTTPS alike, so a relay must speak it too; n0's relays and current CDNs do. A classical-only peer can't connect in either direction (tested). |
| The iroh endpoint key is derived from the device's signing seed (`endpoint key`) and iroh's own address publishing is off | Stable endpoint ids across restarts; addresses go only to the boards, encrypted, by B5. |
| Messages are framed in the shim (big-endian u32 length, then bytes) on one QUIC stream per channel; datagrams carry the channel's 4-byte tag | One FFI call per message. The tag is chosen by the opener, dialers even and listeners odd, so the two sides never collide. |
| One link per device pair: a link that comes in replaces the one there, except while this device is dialing the same peer and has the lower device id; then it refuses with close code 2 and the other side keeps this device's dial | Both sides reach the same survivor without a coordinator, and a peer that restarted is never locked out by a dead old link. |
| `LinkKeeper` sweeps the wanted devices every 3 minutes and backs off per device, doubling to 30 minutes; `tryAllNow()` on foreground | The design's reconnect schedule, kept apart from who is wanted (B4 and B5 feed it). |
| Keepalive 5 s and idle timeout 30 s on every link | One link per pair carries everything; rooms may want 1 s (queue). |
| Boards sign in the shim: BEP44 (Ed25519) on the Mainline DHT through [n0-mainline](https://crates.io/crates/n0-mainline), pkarr's signed DNS packet over HTTP, Nostr events (secp256k1) through the [nostr](https://crates.io/crates/nostr) crate | These are the boards' own formats and CryptoKit has no secp256k1; Swift derives every key from a slot secret through `Suite` and hands the shim seeds only. Ported from the Rust Burrow, where all three worked alone. |
| A board slot is one 32-byte secret shared by writer and readers; each board gets its own key from it (`board dht key`, `board pkarr key`, `board nostr key`, `board nostr tag`) | Readers find the record without knowing anything else, keys never cross boards, and changing the secret (daily, by its owner) moves the record. Whoever holds the secret can overwrite, so what a record says is authenticated by its owner inside the value. |
| Public-room announcements are Nostr events with an expiry tag, a topic tag (a digest of the app's topic) and NIP-13 proof of work, 20 bits by default; readers drop expired and under-worked ones | A Mainline DHT item holds 1000 bytes, too small for an announcement with 1 KiB of app content (queue). |
| One proxy bridge in the shim: a local HTTP proxy with a random password that tunnels through the configured HTTP or SOCKS5 proxy, for iroh, pkarr, Nostr and mail alike | iroh only speaks HTTP CONNECT proxies; one bridge gives every client the same route. Behind a proxy the endpoint is relay only and the DHT is off, since UDP can't follow. |
| Mail is the Rust Burrow's code: chatmail accounts by `POST /new`, PGP/MIME with a password-encrypted (SKESK) message under a 32-byte key the caller picks, SMTP send and IMAP fetch and delete ([async-imap](https://crates.io/crates/async-imap), [async-smtp](https://crates.io/crates/async-smtp), [rpgp](https://crates.io/crates/pgp)) | Chatmail only relays encrypted mail; no mature Swift IMAP, SMTP or OpenPGP library exists. Which key and what payload are the carriers' business (B8). |
| The relay probe uses the endpoint's TLS settings (TLS 1.3, X25519MLKEM768 only) | "Working" in the network check then means the endpoint can really use that relay. |
| `BurrowTestNetwork` runs everything in process on loopback: an iroh relay, a 5-node Mainline DHT, a small Nostr relay, a small pkarr relay, an SMTP and IMAP server and a SOCKS5 proxy, with switches (restart, forget, impostor, relay only, proxy, each board alone) | Real protocols with no outside service, so cross-device tests run the same in CI and on a laptop. `BurrowTestSupport`'s in-memory network stays for fast logic tests. |
