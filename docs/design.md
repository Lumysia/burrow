# Design decisions

Each line is a choice made in code and the reason for it. A newer choice replaces the line it supersedes.

## Libraries

| Need | Choice | Why |
|---|---|---|
| Cryptography | Adopt CryptoKit, through [swift-crypto](https://github.com/apple/swift-crypto) 5.2 | On Apple platforms swift-crypto re-exports CryptoKit; on Linux it is the same API over BoringSSL. Both have ML-DSA-65, X-Wing and HPKE with X-Wing, checked against the same vectors here. |
| Database | Adopt [GRDB](https://github.com/groue/GRDB.swift) 7.12 | Mature SQLite toolkit with WAL pools, observation and FTS5 on by default; runs on Linux (contributor-maintained there, so our Linux CI is the guard). SwiftData passed: Apple-only and too coarse for logs. |
| Wire and storage encoding | Adapt [SwiftCBOR](https://github.com/valpackett/SwiftCBOR) 0.7: its writer (sorted keys, shortest forms) and `CBOR` item type, with our own reader (`CBORReader`) and Codable layer (`ItemEncoder`, `ItemDecoder`) over its `CBOR` items | CBOR is a standard (RFC 8949) and the library is actively maintained. Its parser builds maps as `[CBOR: CBOR]`, and a map whose keys are equal maps in different orders traps inside that dictionary (found by the fuzzer), so the reader is ours: Wire's subset only (text map keys, definite lengths, no tags), lengths checked against the input, depth limited. Its own Codable decoder traps on an integer out of a field's range (a remote crash) and can't put sets in a fixed order, so the Codable layer is ours too: checked conversions, sorted sets and non-string-keyed dictionaries. Decoding re-encodes and compares, so only the deterministic form is accepted. swift-protobuf passed: code generation and mapping layers for every type. |
| Wire shapes | Adopt CDDL (RFC 8610) in `docs/wire.cddl`, checked in CI with [anweiss/cddl](https://github.com/anweiss/cddl) 0.10 against one fixture per rule; a Swift test reads every fixture back exactly | The schema is the spec another implementation reads, and neither it nor the fixtures can drift from the code. Prose shape descriptions passed: they rot. |
| Hostile input | A libFuzzer target (`Sources/BurrowFuzz`) decodes every wire type and witnesses times; CI runs it for 60 s on Linux, seeded with the wire fixtures | `Wire.decode` is the one door for peer bytes. Checked: with the original integer trap put back it crashes within two minutes. Without `-DFUZZING` the same target replays files, for reproducing a crash anywhere. |
| Recovery phrase | Write our own BIP 39 encoder (`RecoveryPhrase`) over the standard English list | No maintained, widely used Swift BIP 39 package exists; the encoding is 40 lines and the checksum is CryptoKit's SHA-256. |
| Base32 for ids and friend codes | Write our own (Crockford alphabet) | A few lines; no dependency is worth it. |
| Locks | `Synchronization.Mutex` | In the standard library from Swift 6 on every platform we target. |
| Record merging | Write our own, following the dots and causal context of delta-state CRDTs ([Almeida, Shoker, Baquero](https://arxiv.org/abs/1603.01529)) | [heckj/CRDT](https://github.com/heckj/CRDT) (MIT, Swift) is state-based with timestamp tombstones and unmaintained since 2024-12; automerge-swift is a document CRDT over a Rust core that knows nothing of who may write; p2panda's log sync is the same per-author log idea, in Rust. Our five rules are a few hundred lines, checked by a convergence test over random histories and delivery orders. |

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
| Hybrid time is wall clock, counter and device; it only breaks ties between concurrent record changes. A clock never witnesses a time more than a day ahead, and no entry is refused for its time | Causal order comes from dots, so a change made after seeing another wins whatever the clocks say. Refusing a far-future entry would stall the signed log behind it and depend on each receiver's clock; with dots such a change wins ties only until anyone changes that key again. |

## Sync

| Choice | Why |
|---|---|
| Each device keeps one signed, hash-chained log per scope; a device holds each author's log up to its contiguous position, and later entries wait for the gap | Catching up, backfill, relaying for friends and carriers are all "send what the other lacks", from any device that holds it, with the author's signature intact. |
| A pair scope is the sorted pair of people on the wire (`LogScope`) | Both people sign and look up the same scope. |
| Every record change is named by its position (author device, sequence), a dot; `set` and `remove` carry the dots they saw, which are retired on every device, and a dot that hasn't arrived yet is remembered as superseded | The causally later change wins without trusting clocks, a remove only removes what it saw (add wins over a concurrent remove), and no tombstones are kept, so snapshots can't resurrect anything. |
| Only dots of the writer's own person are retired | A friend writing in our pair scope can't remove my values. |
| Record state is computed from stored entries per kind and rule, whether or not the kind is registered here; the registry stores each name's rule and readers | Devices with different app versions compute the same state; a kind a newer app added appears complete once this app registers it. |
| Records for `ownAndFriends` are written to the own scope first and copied to every pair scope with the original's dot and time as `origin`; a new pair scope is seeded the same way from the current rows. In a copy, a retired origin stays a tombstone | No fourth scope kind, and removing a friend touches no one else. A change has one identity in every copy, so a removal reaches copies its writer never saw, and a stale device's seed can't bring back what was removed: copies may arrive more than once, so their tombstones are kept. |
| In the own scope a retire leaves a marker only when its dot hasn't been applied yet | A removal that arrives before its add still wins, and two devices removing the same thing leave nothing behind. |
| On a link the lower device id opens one `sync` channel; each side sends its holdings per shared scope and pushes what the other lacks; a peer's report never lowers what we think it holds | One channel per link, no request round trips, and no resend loop when a peer refuses entries. |
| An entry counts as backfill when its time is before this device joined the scope (its first catch-up there) | Missed messages after a week offline still notify; history restored to a new device doesn't, and a late #40 after #41 stays unread. |
| A gap is missing only on a signed prune note (past retention) or when every active device in the scope but this one has reported not holding it | An expired carrier or an unanswered device is never a reason; anything else is "waiting for a device". |
| Whoever hands a parcel to a carrier envelopes it under its own current sender key | Every device in the scope may read and relay the inner entries anyway, and the inner signature still proves the author. |
| Every parcel carries its sender's holdings, so a parcel back is a receipt; the sender remembers what it handed each device and the next parcel continues from there until a report says otherwise; a device that received entries owes a receipt in its next parcel | A backlog bigger than one parcel arrives over several, the receiver sees what is still waiting, and a lost parcel is resent once a report shows it never arrived. |
| The engine runs on its own serial queue, closes a gap 64 entries per transaction with a yield between, and sends history in pages paced by the peer's acknowledgements | Blocking SQLite and signing never hold Swift's shared pool, a long backlog doesn't stall the engine's other callers, and memory stays bounded. |
| A sender key changes when the readers change or after a day, and seeds are forgotten after 30 days | The design's forward secrecy bound. |
| The author prunes its own expired message entries with a signed note naming exact ranges; other devices delete their copies on that note | Records and other entries in the same log stay, and a reader that never had the range sees it as past retention. |

## People and devices

What others do with device lists, recovery and identity checks, and what we take:

| System | What it does | What we take, or why not |
|---|---|---|
| WhatsApp multi-device ([whitepaper](https://www.whatsapp.com/security/WhatsApp-Security-Whitepaper.pdf)) | The primary phone signs the list of companion devices; senders encrypt only to listed devices; the safety number covers every device key | Adopted: one keeper signs the list and nothing else counts. Its 35-day list expiry is not: a keeper that is offline for a month would cut its person off, and we have no server to re-sign from |
| Matrix cross-signing ([MSC4153](https://github.com/matrix-org/matrix-spec-proposals/pull/4153)) | A master key signs a self-signing key that signs each device; devices not cross-signed are now excluded | Adopted: a device counts only when a root-signed list names it. Not its three-key hierarchy: the root lives on the keeper alone, which is what stops a stolen ordinary device from signing itself back in |
| Keybase ([sigchain](https://book.keybase.io/docs/server), [per-user keys](https://book.keybase.io/docs/teams/puk)) | Any device may add or revoke devices; paper keys recover; revoking rotates the per-user key | Adopted: the list is a chain, each version naming the one before, so forks show. Not "any device signs": a stolen unlocked phone could add a device that outlives its own removal |
| Signal ([safety numbers](https://signal.org/blog/safety-number-updates/)) | One code per pair of people, the same on both phones, shown as digits and a QR code | Adopted: the safety code is per pair and symmetric, read aloud as words or scanned |
| Apple iMessage ([Contact Key Verification](https://security.apple.com/blog/imessage-contact-key-verification/)) | Key transparency, plus a code people compare in person | Adopted: comparing in person settles what signatures can't (a replaced root key, a conflict). Not key transparency: it needs a log server |

| Choice | Why |
|---|---|
| The person id is the digest of the root key's public halves (`person id`), and the root is the seed of the root signing key | Anyone holding a list checks who signed it with no other lookup; the recovery phrase still names the same person after every device is lost. |
| A list is accepted at any higher version of its chain, and a fresh start is a new chain dated when it started | Only knowing version 10 must not block version 83, and the device restoring from the phrase can't know the last version. |
| Every version seen is remembered as (chain, version, id, previous); a person in conflict stays at the current list and keeps the rival for the person to settle | Forks show even when versions are skipped, and neither side wins by being heard first. |
| A device id is the digest of its person and its key | Nobody can list my device id with my public key, so an entry in a shared group can't be attributed to another person. |
| Every device ever listed is kept with its key | Entries written before a removal keep verifying, and a fresh start doesn't erase what old devices wrote. |
| The handshake credential is the device's current signed list, and admitting a peer first learns the list it brought | Lists spread on every connection, so a removal reaches whoever the person's devices meet. |
| The keeper appends each new list to every scope it is in, before anything written under it | Devices replaying history (a new device, a group member who isn't a friend) learn every version in order, so they can judge what was written under each; no separate path for lists. |
| A removed device ends, in each scope, at the highest end note from its person's keeper; until one arrives each device holds it where it was when it heard of the removal. A device holding more than the keeper's note says so in a held note, and the keeper raises its note to that | Nobody can tell a thief's entry from a real one by content or clock, so the line is when each device heard. Pins stay out of the list, which travels to everyone and would show each reader all of a person's scopes. Notes only rise, so every device ends at the same place. |
| An end note counts only when the list named by its basis names its author as keeper and leaves the device out; a held note only from a device active in that scope | A removed or ordinary device can't move anyone's end. |
| Each device publishes a weekly receiving key as a per-device record for its person and friends; private halves are deleted after 70 days and nobody seals to one older than 8 weeks | The design's forward secrecy bound; the record path already reaches every device that seals to it. |
| Device names and colours are a latest-per-key record of the person, keyed by device id | Any of the person's devices may rename any other, and the latest change wins. |
| Sync reads people through `PeopleMembership`, which reads only the people tables; friends' receiving keys come from the engine attached after it is built | The engine needs the membership to start and the membership needs the engine's records; the late attachment is the one place that cycle is cut. |
| Linking: the new device shows a code with its key id and a 16-byte secret; the scanning device proves the secret and sends its list; both show four words from a transcript of the code and that list | The proof keeps strangers who reach the new device from starting a link; matching words show both screens are talking to each other. A failure before the words keeps the new device listening, one after them ends the session. |
| A device that isn't the keeper asks it with an own-scope message and waits for the list that names the new device; the keeper's answer survives its restart | No separate path: the request reaches the keeper whenever it next syncs, and a denial travels the same way. |
| On the scanning device the recovery phrase signs the new list without keeping the root | The phrase covers a keeper that is away, without making a second keeper. |
| Handover: the keeper signs a list naming the new keeper, then seals the root to that device's receiving key (bound to the list id and the key id); the old keeper deletes its root only when the new one says it has it | The root is never in a log in the clear, and a handover that doesn't arrive leaves the old keeper able to retry instead of nobody holding the root. |
| A lost keeper is replaced by entering the phrase on any listed device, which signs a list without the old keeper; every device lost means a fresh start, a new chain with only the recovering device | Same person either way, so friends need do nothing; the fresh start can't know the last version, which is why chains exist. |
| When a keeper first learns a removed device it writes an end note at its own position, also for devices it learns only from an old list | After a fresh start the new keeper's notes start at nothing, so every friend's device that holds more answers with a held note and the history comes back up to where they heard. |



## What sync needs from people, friends and groups

Sync learns who is in a scope only through `Membership` (`Sources/BurrowSync/Membership.swift`); B4 implements it for devices, B5 adds pair scopes, B6 groups.

| Call or duty | What it must give | Why |
|---|---|---|
| `scopes()`, `scopes(sharedWith:)`, `scopes(for:)` | Every scope this device is in; those a person may read (all of mine for my own devices, the pair and shared groups for anyone else); own, or own plus every pair, by readers | Decides what to dial, what to offer a peer and where records are written |
| `devices(in:)` | Every device whose entries count in the scope, removed ones included with their `Standing`, each with its verifying key from a signed device list | Entries are verified against these keys; history written before a removal must keep verifying |
| `Standing.removed(through:)` | The end of a removed device per scope: at least what this device held when it learned of the removal (`SyncEngine.positions(of:)`), raised by the keeper's end note in that scope's log; `nil` only after a fresh start, before anything is known | Entries past the end are refused and the device is no longer served or dialed. An end only rises; `membershipChanged()` then re-runs buffered entries and asks linked peers to resend from this device's real positions, so entries refused under the lower end come back |
| `sealingKey(of:)`, `openingKey(for:)` | The device's current weekly receiving key, or `nil` once it is over 8 weeks old; this device's opening keys by id until they're deleted | Sender keys are sealed only to fresh receiving keys |
| `basis(of:)` | The digest of the membership state the next entry is written under (the device list version for own and pair scopes, the latest group change for groups) | Recorded in every entry so readers can judge it against later removals |
| `membershipChanged()` | Called whenever any of the above changes | Re-checks open sessions, seeds new pair scopes and dials new devices |
| `forkedLogs()` | Read by B4 to tell the person | A device that signed two entries under one number has its log stopped |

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
