# Burrow design

The decisions behind Burrow, why, and what was rejected, then the threat model and what each party can see. The wire format is in [protocol.md](protocol.md), known gaps in [queue.md](queue.md). Everything else, read the code.

## Goals

- No servers: nothing to sign up for, nothing to shut down.
- One person, several devices: friends see the person, not the phone.
- Confidential against someone who records traffic now and has a quantum computer later, and against a break of elliptic curves alone.
- Small enough to read. Seams only where a real second option exists.
- A stable API, breaking changes announced in the changelog.

Not goals: anonymity against a global observer (use Tor or Veilid), large public groups, storing things for strangers, voice in rooms, public lobbies. Shared activities and screenshot sharing are for apps to build on presence, groups and attachments.

## Decisions

### Prior art

- **Own** people and devices, the post-quantum handshake and suites, the mailbox and seeding policy: no candidate has them in this shape.
- **Adopt** iroh, `iroh-blobs` and p2panda's group crates (below; p2panda is the closest match but not post-quantum, with X25519, XEdDSA and HPKE internal and Ed25519 in its core types, hence vendored with swapped primitives).
- **Rejected**: Veilid (a whole routing network on every phone, its post-quantum crypto kind not shipped), Berty/Wesh (Go through gomobile, heavy on mobile, not post-quantum), Keet/Holepunch (a different JavaScript stack), Jami (GPLv3 does not fit an MIT core).
- **Ideas borrowed**: Veilid's numbered crypto kinds (suites), Holepunch's blind peers (holders seeding what they cannot read), Wesh's multi-device accounts.

### Network

- **iroh for transport**: QUIC dialled by public key, hole punching, relay fallback. Rejected libp2p (public relays only help set up punching, about a third of punches fail), Tailscale (account and control server), WebRTC (no free TURN), tailcat (Tailscale's data plane without an account, open-sourced 2026-08: per its README no stability promise for its Go API, CLI or wire format, and its public DERP relays have no uptime promise and may be revoked; it is one server and its clients reaching each other through a secret address passed by hand, with no discovery of a peer's current address, and it carries WireGuard, a Go runtime and gVisor's TCP/IP stack into the app, where iroh gives many-peer QUIC streams and datagrams with signed address records in one Rust crate).
- **iroh's relay, no relay of our own**: it speaks HTTPS with a WebSocket upgrade, so a self-hosted relay is a web service on 443 behind any domain, path or CDN ([relays.md](relays.md)). n0's public relays are the default (free, rate-limited, meant for development, easy to block), apps say so and take the user's own or none. `?token=` in a relay URL is sent as iroh's bearer token, so a circle can keep a relay to itself.
- **ALPN `h3`** so a QUIC Initial does not name Burrow. No further HTTP/3 mimicry: relays on 443 are the disguise.
- **aws-lc-rs as the TLS crypto provider**: its first choice is X25519MLKEM768, so the transport itself resists record-now-decrypt-later. Costs about 1.1 KB per direction in the first flight (one more UDP packet each way, no extra round trip). It still accepts plain X25519 from a peer or relay that offers nothing else.
- **A proxy carries everything when set** (system, HTTP CONNECT or SOCKS5): no UDP socket at all (no direct paths, port mapping, DHT or LAN), every connection relayed over TCP, discovery left to Nostr (through the proxy) and friends. iroh speaks only CONNECT and only for relays, so the node runs a loopback CONNECT bridge guarded by a random password that tunnels to the user's proxy (SOCKS5 through `tokio-socks`, name resolved by the proxy). iroh, push and Nostr all use it. "System" is `ALL_PROXY`, `HTTPS_PROXY`, `HTTP_PROXY`, then on Apple `CFNetworkCopySystemProxySettings`. A VPN app needs nothing from Burrow. In auto mode the system proxy is followed as it changes (a `Route` every bridge, Nostr client and mailbox reads at connect time; a change ends the bridge's open tunnels so the relay reconnects the new way), so turning a proxy app on after start works; checked every 30 seconds and on catch-up, since no portable change notification exists. `src/proxy.rs`.
- **No Tor (Arti)**: a heavy dependency for little gain over Nostr relays and relays on 443.
- **Dial on learning an address**: a new address for a device without a session dials it. An address sharing no direct address with the known one may mean the device restarted: the old session is dropped only once QUIC's idle timeout has ended it, so an old address from a record or a NAT that maps each destination differently never cuts a working session.
- **Home relay by what friends reach**: a device is reachable only through its home relay, and iroh picks the nearest. Every 10 minutes a device pings each relay it knows and tells friends and own devices which it reached; each report carries the time to every relay. Among the relays reached by the most of them, it takes as home the one with the lowest sum of its own time and their median time, keeping the current home unless another is more than 20% quicker, and holds it by setting the others aside (relays with a token stay, since their token is needed to dial friends homed there), and lets go when the choice changes or the home relay has not answered for two checks a minute apart, so iroh picks again. iroh still dials any relay a friend is homed on.
- **Keep a link to every friend and own device**: on start, then every 3 minutes, a device dials each one it has no session with (looking it up on the boards), trying an unreachable one less and less often (up to every 30 minutes); `catchUp` tries all again at once. QUIC keep-alives hold the session, so "connected" means reachable now: a stopped device closes its sessions and one that vanished drops after the idle timeout (under a minute). Rejected a periodic signed presence ping: it needs its own expiry and sends what the open session already shows.

### Discovery

- **A refused connection to a Nostr relay is tried again within the same wait**: once a second for up to 8 s, without growing a watch's backoff. Proxy apps answer CONNECT with 503 now and then when their own route flaps; backing off on that hid public rooms for minutes, and a listing a relay refused waited for the next refresh. A timeout or a closed socket still counts as unreachable.
- **Two boards, either alone is enough**: every record kind (address, door, letter, room, recovery, friend code) and every public room listing is written to the mainline DHT and to Nostr and read from both, and each feature works with only one of them reachable: Nostr alone behind a proxy that carries no UDP, the DHT alone in mainland China where the Nostr relays are blocked. `tests/boards.rs` and the lobby tests run each with one board. Up to 0.26, public room listings were on Nostr only.
- **Sealed pointers under daily blinded keys** (as Tor v3 onion services): a device's addresses are sealed so only people who know the person can read them, under a key only they can derive, changing daily. Watchers cannot list users, link records across days or read addresses. iroh's own Mainline publishing (plain addresses under the endpoint id) is not used.
- **Several sources at once, first that works wins**: friends, the LAN, the Mainline DHT, Nostr relays. A result counts when it opens and the device passes the handshake. Invite links also carry the last known address.
- **One board seam** (`src/board/`): put a signed record under a public key and salt, read the newest by sequence number. Every record goes to every board, a put counts when one board took it, a read keeps the newest that checks out. Addresses, letters, room records, link codes and recovery records all use it.
- **Friends pass pointers** (`src/gossip.rs`): a circle finds itself with no public network. A friend passes only what it was handed and cannot open a pointer without the finding secret.
- **LAN by mDNS under daily tags, not the device id**: the device id never changes and would let anyone on a café network follow a laptop between places. Uses `swarm-discovery` (Apache-2.0) with iroh's service name `irohv1`, so the LAN sees an iroh device. Rejected `iroh-mdns-address-lookup`: it announces the device id. Apps can turn it off, and it is off behind a proxy.
- **Nostr through the `nostr` crate plus our own WebSocket client** on `tokio-websockets` (already under iroh). Rejected `nostr-sdk`: it brings a database, gossip and its own WebSocket stack, and its connections would bypass the proxy. The Ed25519 record signature is what readers check, since anyone can make a Nostr key. The event author is derived from the record's keys, so a stranger who sees a `d` tag cannot bury the record under newer junk, and records cannot be linked by author. The default relay list (`NOSTR_RELAYS`) is four relays that took and served records in a live check, data not a promise.
- **A new finding secret whenever a friendship ends or a device leaves the list**, so an ex-friend or removed device loses track from the next day's records.

### Cryptography

- **Trust never rests on X25519 or Ed25519 alone.** Where a protocol forces Ed25519 (iroh endpoint ids, QUIC raw-public-key TLS, BEP 44, Nostr), it is an address only: a forgery can fail a connection, never impersonate or read.
- **Our own handshake on every connection**, after QUIC: an X-Wing KEM keys everything, and hybrid signatures (ML-DSA-65 and Ed25519, both must verify) by the device key cover the whole transcript. A standard signed-KEM pattern (Noise KK shape with a hybrid KEM), nothing new.
- **Crates**: ML-DSA from `aws-lc-rs` (AWS-LC, in modules submitted for FIPS 140-3). X-Wing from RustCrypto `x-wing` on `ml-kem` (no independent audit), because `aws-lc-rs` has no X-Wing and no key generation from an X-Wing seed; it moves when it has. Checked against published vectors in `tests/vectors/`. Suite code: `crates/burrow-suite`.
- **Whole numbered suites, not à-la-carte algorithms**, negotiated with the offers inside the signed transcript, so nobody in the middle can force a weaker one. Releases raise a floor and delete old suites. Everything carries its suite, so old data still reads after a switch.
- **Versioned everything**: capabilities in the handshake, a version on every message, item, record and snapshot. postcard is not self-describing, so unknown kinds and versions are skipped, not fatal.
- **Records carry only small sealed values** (addresses, short letters): an ML-KEM key (1184 bytes) does not fit a BEP 44 value (1000 bytes) or a short link, so KEM keys travel in device lists over sessions.
- **Committing encryption** for items and group data: ChaCha20-Poly1305 alone does not commit to its key, so each ciphertext also carries a hash of its key, and every recipient opens the same plaintext.

### People and devices

- **A person is an identity key from a 32-byte root** held only in the recovery phrase and on one keeper device. Each device has its own keys, listed in a device list the identity signs, which is every device's certificate. Rooms and connections use device keys, so two devices online at once never clash.
- **Why a keeper**: a device holding the root could sign itself back onto the list after removal, or move the person to keys it controls. With the root on one device, removing a stolen phone means something. The list names the keeper so all devices agree; only it signs list changes and rollovers, it cannot remove itself, and on handover it takes the list naming the new keeper before sending the root, then signs nothing.
- **Lists form a hash chain** with versions and an issue time. Friends keep the newest per person, so a removed device stays refused after a restart. A removed device learns it from the next sibling it meets and refuses to send rather than send into the void.
- **New keys by rollover**: a statement signed by the old and new identity keys. The first valid one a friend sees wins.
- **Recovery makes a new identity B and rolls over from A**, instead of continuing A: the recovered device has none of A's state (lists, friends, keys) and cannot know whether a lost device still holds A's root. It runs only on a folder with no device list, so it never forks a person who still has a device. With a device left, link from it instead (and hand it the keeper role); `recover` with the phrase on a named keeper that lost its root only puts the root back.
- **Friends find a recovered person through a recovery record** that only the old root can write and only holders of the recovery key can find or read. A recovery key cannot be taken back, since the phrase alone must be able to make it again.
- **Shared secrets have owners**: the pair secret is derived from two halves, one per person; each half and each finding secret is changed only by its owner's devices and stamped with their signed list version. Two people's lists change independently, so a single shared counter cannot order rotations from both sides. With owners nothing merges across people, a receiver bounds every secret by a list it verified, and a removed device's keys always lose. The pair is derived on use, never stored, so no device holds a stale one.
- **Friendship answers are owed, not sent once**: Accept and Remove are kept and given on every session and every minute until delivered.
- **A request carries a fresh reply secret**, not the finding secret, so whichever of the answerer's devices replies can find the asker without the asker handing a stranger its finding secret.
- **Friend codes reach only "send a request"**: a code is the first 80 bits of the person id in Crockford base32, 16 characters shown as `XXXX-XXXX-XXXX-XXXX` (input ignores case, dashes and spaces, reads I and L as 1 and O as 0). Each running device publishes a daily `code` record (DHT and Nostr) holding a card: person id, its own endpoint, the person's live ticket, the profile name and fields, signed by that device. A finder checks that the person id carries the code and the device signed the card, then connects to that device, which must prove it is on the person's list, before showing the name and fields for the person to confirm; the request is the invite path from there. Presence, addresses and profile stay friends-only. Why 80 bits and not 12 digits (39 bits): a 39-bit code can be matched by grinding identity keys on ordinary hardware, so anyone could pose as anyone's code; 80 bits puts that out of reach, so one code means one person and the lookup needs no list of candidates. Others: Switch friend codes (12 digits) work because Nintendo's server holds the mapping; Tox shows the whole 76-hex-character key plus an anti-spam value; Briar and Keet use links only; Session shows a 66-hex-character id and sells short names on its own chain. Burrow has no server or chain, so the code has to carry enough of the key itself. Invite links stay the stronger path (limited uses, revocable, expire).
- **A `door` record per ticket lists all the person's devices**, so an invite shared from a phone that is off still works.
- **Lock order `local`, then `history`, then `circle`** in the node: one order, no deadlock between a list change and readers of the circle.
- **Secrets in 0600 files on an unsigned Mac app**, not the Keychain, which ties an item to the signature that made it and would ask for the login password on every ad-hoc update. Signed apps and iOS keep the Keychain.
- **Device names are an overlay, not a list change**: any of the person's devices renames any of them at once, synced like blocks (newest stamp wins), since a name is a label and never trusted; the signed list keeps the name from linking. Rejected a rename request queued for the keeper: a pending state for a label.
- **A replacing change goes out on every open session** to a device (two devices that learn each other at once hold two sessions, which are not ordered against each other).

### Messages, seeding, attachments

- **Direct delivery first.** The DHT mailbox (letters) is a fallback for short notes to a friend who is offline.
- **Items wrap their key to each recipient device's long-lived X-Wing key**, so they can wait for a device that is offline. The price is no forward secrecy for stored items (threat model).
- **Delivered means the recipient's app kept it** (`Took`): stored, then confirmed, then told. A crash in between means the item is handed over again and dropped by id.
- **The recipient passes the sender's own copies on**: an item carries wraps for the sender's other devices too, so a friend that got one with more wraps than it has devices queues it for each of the sender's other devices (it cannot tell which wrap is whose). One that already has it answers `Took` at once; one that cannot open it drops it. So an own device that was away gets the message even when the sending device is gone by then.
- **Weekly receive keys instead of moving DMs onto group logs now**: each device signs a fresh X-Wing key every week and keeps its secret 70 days; senders wrap items to it. Same coarse forward secrecy as group secrets for about a day of work, with no item format change (a device tries its kept keys, newest first, then its device key). Keys travel over sessions rather than the device list, since only the keeper signs the list.
- **Edits and deletions are signed changes, not rewrites**: a DM change is an item (kind 3) and a group one a data payload, so both travel every path a message does and the sender's signature names the author. Recipients keep the entry as a tombstone with no text, so a late copy from history or a holder cannot bring the message back; deletions for oneself are remembered per conversation for the same reason.
- **Own devices fill in each other's conversations when they meet**: per-conversation digests first, ids only where they differ, then the missing entries, merged in sent order and counted as read. Rejected replaying stored items: they expire after 30 days and a device linked later has no wrap in them.
- **Only mutual friends seed**, at most three, after three seconds without delivery. Rejected holders who are not the recipient's friend (friends of the sender only, friends of friends with a voucher): they would learn the recipient's IP and make every node a service for strangers, for little gain.
- **Every own device carries what it holds**: a device that gets its person's copy of a direct message queues it for the friend too, and when it cannot deliver, hands it to a live mutual friend like the sender does; any device hands a mutual friend who connects later the items still waiting for other friends (without attachments, which the recipient fetches from the sender's devices). So a laptop left open delivers for a phone that sent and went offline, also through a friend who comes online after both.
- **A short message also goes as a letter**: a direct message without attachments whose text fits a letter (222 bytes) and is still undelivered 30 s after sending is also posted as a letter (DHT and Nostr) by the sender, and by each own device that covers it. The letter carries the message id, so the recipient shows it once as the message whichever comes first, and the letter is withdrawn from the outbox when the message is delivered. This reaches a friend when no device of the sender and no mutual friend is online with them; a longer message or one with attachments still waits for a device. 30 s rather than minutes because a phone app gets about that long in the background before it is suspended.
- **Own state travels like messages when own devices don't meet**: besides the live exchange between own devices, every device seals its own-device state (friends and their keys, removals, own profile, notes, settings) to its other devices as items and has live friends hold the newest copy, the same seeding path messages use. A device that comes back asks every friend it meets for its own tag too. One mechanism for every device and platform; holders see only sizes and that it came from this person. Rejected: letters and mailboxes for this (letters are too small, mailboxes are opt-in and per friend).
- **Saved messages are a conversation with yourself, not a new kind of thing**: the same direct items, addressed from and to the person and sealed to its other devices, so edits, deletions, attachments, own-device catch-up and carrying by friends (under the own tag) all apply unchanged. Everything still waiting for one's own away device is carried that way, not only notes.
- **A friend's profile has one source on each device**: the profile as last heard lives in the circle (synced own-device state) and is what the app shows; the app layer keeps no copy of its own. A profile change also travels as an item (kind 6) to every friend, so common friends carry it to a friend who is offline, like a message.
- **Held is a promise someone made**: a message counts as held only when a holder answered (`Holding`), an own device took its copy while the friend still waits, or a mailbox took the deposit; never because it was sent. Held and delivered marks are own-device state (wire 38 live, item kind 5 carried), so every own device shows the same state.
- **No split by size**: a per-friend cap and expiry are the only seeding limits, data the app sets (`SeedPolicy`).
- **Attachments are iroh-blobs blobs** (content-addressed, BLAKE3-verified, resumable), each sealed under its own key.

### Rooms

- **One wire version, separate from releases**: `WIRE` and `OLDEST_WIRE` travel as signed handshake capabilities, so a peer cannot be shown older or newer than it is by anyone but itself; apps compare ranges and say who needs the update. Older releases send no version and count as 1. Capabilities rather than a new message, because every release already sends and checks them at the handshake.
- **Presence says what a person does as the app's bytes**: `Active { activity, room }`, 1 KiB in all; Burrow ranks and forwards it and never reads it, so no app's notion (a game, a song) is in the core. A new wire kind rather than a reinterpreted one, so an older peer skips it instead of misreading it.
- **A room is named by a topic and passphrase** (Argon2id, salted with the topic). Friends' rooms skip the passphrase: an open room is in their presence.
- **The host forwards everything**, so it sees the room's traffic. A guest proves the room secret bound to its session, so knowing the host's address is not enough.
- **A room is a plain datagram and stream API with slots**, plus short text lines; virtual-LAN bridging is for apps. Lines are in Burrow because only the host can give everyone one order and a late joiner the last ones.

### Public rooms (`src/lobby/`)

For strangers. Hosting or joining one is the person's choice, and apps ask first: their privacy drops for that room.

- **A throwaway node per public room**: a fresh identity, device and endpoint, in memory only, dropped when the room closes. Strangers never see the person, their friends, their devices or another room they were in. Two public rooms in a row share nothing but the IP the relay sees.
- **Relay only**: the throwaway node has no direct transport (no UDP, port mapping, DHT or LAN), so strangers get no IP address. Needs relays; behind a proxy it uses the proxy like the rest. It starts with only the relay the main node is home on (any relay URL is public, so this links nothing), and asks iroh to check again every 15 s until it has a home, for up to a minute. Handing it that relay does not spare the check: iroh takes a home relay only from a network report, and a relay-only node can measure only by HTTPS, three round trips through a proxy. Stock iroh gives a probe 3 s, which a relay one second away never meets, so Burrow carries iroh with a 10 s probe (`vendor/iroh`, see its UPSTREAM.md) until iroh's streaming net-report lands or the timeout can be set upstream.
- **Listings on Nostr**: an addressable event (kind 30078) by a throwaway Nostr key, one per topic the room is listed under (its `d` names the host and the topic, so the events don't replace each other), tagged with a hash of the app's topic (`t`), a NIP-40 expiry and NIP-13 proof of work. Content: the host's endpoint id and relay URL, free and total places, the room secret (public by design, it only proves a guest read the listing) and an opaque app payload, all signed by the host's endpoint key so a listing cannot point at someone else's node.
- **Listings on the DHT too**, for places where Nostr relays are blocked (mainland China): 16 shared slots per topic, BEP44 mutable items under keys derived from the topic hash, so anyone with the topic can write and read them. A host takes the first slot, from one picked by its endpoint id, that holds no other open room, and writes the same host-signed listing there (author = host endpoint id); a watch reads all 16 every 30 s and keeps every version it hears. A listing over 1000 bytes (payload over about 750) goes only to Nostr. Opening a room needs one board to take the listing.
- **Live**: the host refreshes its listing every few minutes and whenever free places change; it expires ten minutes after its last refresh, and a closing host publishes a closed listing. Each is stamped at least a second after the one before, since a relay keeps the lowest id when two stamps tie and could drop the closing one. Watchers keep a subscription open on every relay and see listings come, change and go.
- **The app owns meaning**: topic (game and version, say) and payload are opaque bytes to Burrow; it reads only places and expiry.
- **Host powers, no global ones**: the host caps places and kicks (that throwaway device is refused for the room's life); anyone ignores a slot locally. A block outlives nothing, since identities do not repeat.

| Limit | Value |
| --- | --- |
| Proof of work | 16 leading zero bits of the event id; readers drop less |
| Payload, title | 1024 bytes, 64 characters |
| Listings kept per watch | 200, newest first; one per Nostr key |
| Places | 2 to 64, host included |
| Refresh, expiry | every 4 minutes and on change (at most every 15 s), 10 minutes |

### Groups

- **Adopt p2panda's group crates, vendored**: `p2panda-auth` (membership and roles as a causal graph, concurrent changes resolved alike everywhere by "strong remove") and `p2panda-encryption` (DCGKA, after [Weidner et al.](https://eprint.iacr.org/2020/1281.pdf)), 0.8.2, MIT/Apache-2.0, under `vendor/`. Each `UPSTREAM.md` lists every change, so upstream fixes carry over by hand. `p2panda-spaces` is not vendored (tied to p2panda's Ed25519 operation headers and store); `src/groups/` follows its design on Burrow's identities. Changes to auth: the two `p2panda-core` traits defined locally, and a "may add members" condition.
- **Primitives swapped, logic kept**: X25519 identity and prekeys become a device's X-Wing and hybrid signing keys (the ones its list certifies), X3DH becomes the SC-AKE below, HPKE for later 2SM messages becomes X-Wing with ChaCha20-Poly1305, XEdDSA on prekeys becomes the hybrid signature over the prekey and its lifetime (upstream signs the key alone, so a lifetime could be stretched). ChaCha20, XChaCha20 and HKDF-SHA256 stay. DCGKA, 2SM and their tests are unchanged and pass. Neither crate has had a security audit.
- **The data scheme, not the message scheme**: per-message forward secrecy needs every member's messages in order and acknowledged by all. The data scheme opens any entry whenever its secret arrives, in any order, from any member, which suits devices that are often offline. Forward secrecy is coarse instead: secrets rotate at least daily and are dropped after 30 days.
- **Not MLS** (RFC 9420): its commits need one agreed order, in practice a delivery service. With no server and members often offline, commits would fork. DCGKA is built for concurrent changes from members who sync when they meet.
- **The SC-AKE of Hashimoto, Katsumata, Kwiatkowski and Prest replaces X3DH** ([ePrint 2021/616](https://eprint.iacr.org/2021/616), the KEM-plus-signature construction, not its deniable variant, following the authors' [reference implementation](https://github.com/post-quantum-cryptography/post-quantum-state-leakage-secure-ake)). It needs exactly what Burrow has, an IND-CCA KEM and a signature, and authenticates both sides. Rejected PQXDH (its mutual authentication still rests on discrete log, and Burrow has no DH keys) and K-Waay (needs split-KEMs, with no maintained implementation, and batch verification). The reference implementation's PRF is HMAC-SHA256, whose 32 bytes cover only the start of a long signature pad; Burrow uses BLAKE3's extendable output instead.
- **Signed prekeys, not ephemeral ones**: one per device, valid 180 days, replaced after 30, old one kept until it expires, so first messages from older bundles still open. While reused, first messages get X3DH signed-prekey guarantees, not the paper's state-leakage ones.
- **Seats and devices**: the auth graph's members are seats (named by the person id they were added under, holding that person's current list, authoring their entries); the key agreement's members are devices, since each holds its own keys. Apps see people.
- **Roles**: Reader reads. Member also posts. Inviter also adds people as Readers or Members. Admin adds with any role, removes people and changes roles. Anyone may leave. At most 64 people.
- **Members need not be friends**: an add carries the person's signed list and a prekey bundle per device, so every member can check them and open a channel to each device.
- **A seat follows rollovers by a signed chain** (`Moved`), which any member's device may write, since the chain is the authority (a recovered device holds no group, so a friend in the group brings it back). Each seat keeps the path of identities it held: a `Moved` that repeats it changes nothing, one that extends it moves the seat, one that branches off empties the seat everywhere. Why: two rollovers from one root (owner and thief) would otherwise split members by which arrived first.
- **Cuts on removal and demotion**: a data entry names its own auth heads, so a removed person could keep writing entries claiming pre-removal heads under secrets still kept. A `Remove` (or a `Role` without posting) records per device the highest data number held without gaps, and members refuse that seat's data above it unless the entry's heads descend from the removal. Only accepted membership operations count as heads, so the judgement rests on one history nobody can pad. What is lost is what the removed person wrote concurrently that the remover had not seen.
- **Post under the newest secret held by exactly the current devices**, else write a `Rotate` first, and also when that secret is a day old. So removal always rotates, and the next poster heals any gap left by leaving, crossed adds and removals, or a secret from someone removed concurrently. Secrets need no agreement. Entries record publicly which devices got each secret.
- **Future dates are fenced**: entries dated over a day ahead wait unstored, and a secret is taken only if dated at most a day after the entry carrying it. Otherwise one far-future date could pin the group's name, keep entries from expiring, or stop daily rotation and the 30-day drop for everyone.
- **Refused operations still have their 2SM messages read**, so channels never fall out of step. Their secrets are never posted under by those who refused them.
- **A group does not split when the member linking two others is offline**: entries pass over friend sessions, members who are not friends dial each other with the `Group` purpose, and each device publishes its address under a key from the group's newest secret.
- **Sizes accepted**: a prekey bundle is about 6 KB, a first 2SM message about 10 KB, later ones carry a 1,120-byte encapsulation, a new secret for 50 devices about 60 KB. Fine for groups of friends.

### Moments

- **To friends**: signed notes in items, one item per friend, like direct messages, so they wait and are seeded the same way. Readers show only reactions whose signature they can check (their own and their friends'), so nobody learns the audience or the author's other friends. The posting device passes reactions on to the rest of the audience.
- **To a group**: group data, every member sees everything.
- Kept 30 days.

### App layer (`src/app/`)

- **Apps build on `Burrow`, not the node**: the node leaves ordered steps where one mistake loses friends or makes two keepers.
- **One storage seam** (get, durable put, delete, versioned keys `v1/...`, secrets marked for a keychain) instead of a database: a keychain and a folder are what every platform has.
- **Writes settle per key** (250 ms, equal values skipped); ordered steps (setup, each link step, an inbox write before confirming its messages) write at once.
- **Setup is a separate object** (`BurrowSetup`), so nothing that needs a person exists too early.
- **Linking is one call per side** with the UI as callbacks. The keeper names the new device.
- **Rooms**: datagrams and streams stay on the room, since the app owns that channel.
- **Sync exports enter the node's Tokio runtime** (held by the node, the room keeps one too): apps call them from threads with no runtime, and a panic in a non-throwing export is a `try!` trap in Swift. `src/ffi/tests.rs` calls each one from a plain thread.

- **Burrow carries app data, it does not interpret it**: a profile is a name, an optional picture and the app's own fields (`<app>.<name>` keys, 32 at most, 1 KiB in all); per-friend notes and person settings are opaque key-value maps too. Burrow checks only sizes and key shape, signs and delivers them, so a new app concept (an animal, a colour, a nickname, what friends see) needs no Burrow release. They live in the circle with a stamp per entry and go to own devices on every session and change (wire 36), newest stamp wins; a profile is told to each of a friend's devices and remembered per device, so a device that was away still gets it. Rejected: named fields in Burrow (every app change becomes a Burrow change).
- **`BurrowModel` is the observable state apps share** (`apple/Sources/BurrowModel`, no views): one `Friends` object per circle, with the app's taste passed in as a `Look` (scheme, field names, presets, colours, made-up names), so two apps on Burrow keep one implementation of friends, chats, groups, devices and relays. Apps add their own state by subclassing `Friends` (its `open` hooks mark open, close, refresh and events), since views read one object. Views stay in each app until an app's look is chosen for sharing.

### Mailboxes (`src/mailbox/`)

- **Opt-in on both sides**: nothing is held for strangers unless a device volunteers (`volunteerMailbox` with its own limits: total bytes, per-sender bytes, largest item, days kept; anything bigger is refused), and nobody's messages go to a mailbox unless the recipient added it themselves (their own server's link, or one a volunteer gave them). Off by default.
- **Blind boxes**: the recipient makes a seed per mailbox. Each day has its own owner key (from seed and day) and box id (a hash of that key), so the holder sees a fresh, unrelated id every day and never a person id; only the owner key can fetch a box. The recipient registers the next 8 days at once with a hashed token per friend; each friend gets, sealed in a session, the box ids for 30 days and a token key of their own, so only the recipient's friends can deposit and a friend cannot register or fetch.
- **Deposits only of what already waits**: when a direct message, edit or read mark cannot reach a friend, the sender (or the own device covering it) also deposits the already sealed item in each mailbox the friend offered, padded to 1, 4, 16, 64 or 256 KiB or 1 MiB. The recipient fetches on every catch-up and every 45 minutes and takes the items like any others (deduplicated by id).
- **Relay only, throwaway keys**: the mailbox runs on its own endpoint key, not the volunteer's device, with no IP transport; every register, deposit and fetch comes from a fresh throwaway endpoint over a relay, so the holder sees no IP address and no device id of either side.
- Rejected: a holder who knows the recipient (seeding by mutual friends already covers that), and storing on the DHT or Nostr (no size limits or refusal by the holder, and public).

### Notifications

- **No server of ours.** Planned events get local notifications each device schedules, the Mac app keeps the node up in a login item, and iOS uses background refresh while allowed.
- **Pluggable push** (`src/push.rs`): ntfy (ntfy.sh by default), Gotify, UnifiedPush or webhook. Apps subscribe to their instance themselves, so nothing else is installed on the Mac or while the iPhone app is alive. A closed iPhone app can only be woken through APNs, so settings offer "also notify through the ntfy app"; a self-hosted ntfy needs `upstream-base-url` set to ntfy.sh for that.
- **Push topics are random secrets**, one per device, changed by setting new targets.
- **A wake-up is a fixed text**, no names or content; the app fetches the real message over Burrow. At most one per device every ten minutes.
- **A friend picks the URL another device posts to**, so posting is fenced: public https only, the name resolved locally and every non-public address dropped (now and on later lookups), through the proxy when set, no redirects, nothing but the fixed text, 10-second limit.

### Spam

- **No network-wide bans or default block lists**: nobody to run them, and whoever did would decide who may speak.
- **Invites** can be revoked or limited to a number of uses (counting people, the union of what all the person's devices saw), and take at most ten requests per ten minutes per device. A revocation is kept until the invite would have expired, so a device that missed it cannot bring it back.
- **Groups**: adding is its own permission.
- **Public rooms**: proof of work on listings, host caps and kicks, local ignore; see Public rooms.
- **Block and mute per person**, stamped and synced across the person's devices, newest wins. A block ends the friendship, closes their request and sessions, and refuses their sessions, requests and group items. A mute keeps messages but marks them so the app does not notify.

## Threat model

Defended against:

- Recording traffic now to decrypt with a quantum computer later, and a break of elliptic curves alone.
- Relays, DHT nodes, Nostr relays, seed holders and friends of friends: they get ciphertext, sizes and timing only.
- A censoring network that inspects first packets, blocks by SNI, IP and port, decrypts QUIC Initials at scale ([Zohaib et al. 2025](https://gfw.report/publications/usenixsecurity25/en/)), blocks fully random-looking traffic ([Wu et al. 2023](https://gfw.report/publications/usenixsecurity23/en/)) and runs its own DHT nodes. Answers: the proxy path, blinded rotating keys, relays on 443, Nostr. Burrow tries not to stand out. It does not promise to get through.
- In groups: a removed member, or a device taken over and then cleaned up, stops reading after the next update (post-compromise security). Concurrent membership changes converge.

Limits:

- A state that blocks or throttles UDP, blocks IP ranges or whitelists traffic: only the proxy helps, and only as well as the proxy.
- A global observer: no anonymity.
- Deleting for everyone and editing are requests: recipients who already got the message, a holder, or a modified app can keep the original.
- Stored items have only coarse forward secrecy: an item is wrapped to the recipient device's weekly receive key, whose secret is deleted 70 days after it was made (30 days queued, 14 held by a friend, a sender's key up to 10 days old, and some margin), so a device taken later opens only what it recorded in the last 70 days or so. Items to a device whose current key the sender did not have are wrapped to the device key and have none.
- Groups have only coarse forward secrecy: a device taken later opens at most the last 30 days it recorded. A member who copies what they read, and a device compromised while a member, are out of scope.
- The keeper rule binds honest devices only: verifiers accept any list the root signed, so whoever steals the root signs what they like. The answer is a rollover to new identity keys, from the phrase if need be.
- A phrase is the person: whoever holds the old phrase can recover A too, and friends who have not followed yet take the first rollover they see. Recovering while an old device still runs splits the person, since friends who reach the old device never look for the record. A friend offline for all 30 days of the recovery record must be invited again.
- A removed device still knows its person's friends' finding secrets and can look up their addresses until each of them rotates theirs.
- Anyone who knows a room passphrase can publish a host record and take the room's guests and traffic. A passphrase is as private as the people it was given to; apps should say so by the field and not suggest one for a public room.
- Anyone who ever held one of a seat's roots can empty that seat with a rollover of their own. They can never take it.
- A public room's relay sees the throwaway node and the person's main node come from one IP, so its operator can link the two. Strangers learn the relay, which hints at a region. Proof of work slows listing spam on Nostr, it does not stop it; on the DHT anyone with the topic can overwrite its slots. A kicked stranger can come back under a new throwaway identity.
- A push target is a capability: anyone told it can post to it directly.
- An always-on device is a full device of its person ([always-on.md](always-on.md)).

## What others can see

| Who | What they learn |
| --- | --- |
| Anyone on the path | QUIC Initials are readable: iroh's ClientHello carries an SNI derived from the endpoint id, ALPN `h3`, and unusual raw-public-key TLS, a clean fingerprint |
| A relay | Which device ids talk, when and how much. n0's relays live on a few well-known domains |
| A mailbox holder | Per day: a box id, how many token hashes it accepts (about the number of the recipient's friends), how many padded items of which bucket sizes arrive and when, and when the box is fetched. The 8 days registered in one go, and the days fetched in one go, are linkable to each other by that timing; a token hash repeats within a day, so one sender's deposits in a day are linkable. The relay each side uses. Not: person or device ids, IP addresses, the contents, or who the depositors are |
| Any dialler that completes the KEM step | The listener's device keys (queue). The listener's person only after the dialler is admitted. A room host never shows its list in the handshake |
| DHT nodes and Nostr relays | Padded, sealed records under keys that change daily. A DHT lookup tells nodes near the key, from the reader's IP, that it wants that record: an ex-friend holding the old finding secret can run nodes there and see who looks. A new finding secret after a removal shortens that window, padding does not close it, a proxy does |
| Anyone who can read a record | Can also overwrite it, on the DHT and on Nostr |
| The LAN | A daily name that means nothing to them, and the LAN address they see anyway |
| A friend asked for a pointer | That the asker looks for someone whose pointer it holds, nameable only if it is that person's friend too |
| A seed holder | That items came from the sender, when, how many, how large; which went to the same person on the same day; once that person asks, who. So it learns the sender wrote to the recipient |
| A friend asked for seed tags | Roughly how many friends the asker has, from the number of tags |
| An item's routers and holders | Nothing of sender or recipients: wraps do not name their device, and only a recipient can check the signature |
| Moment readers | Reactions of their own friends only. The audience is never shown |
| A push service | When a device is woken and from which IPs, not by whom or why |
| A room host | All the room's traffic |
| Strangers in a public room | The throwaway device and person ids, the chosen name, the host's relay, what is sent in the room (the host sees all of it). No IP, nothing of the real person |
| Nostr relays and readers of a topic | Listings: the topic hash, places, payload and when they change; the poster's and watchers' IPs unless proxied |
| Group members | Each other's person ids, device lists and device addresses, while members. A removed member reads no new entries and cannot find new address records |
| An ex-friend holding a recovery key | That the person rolled over, the new person id and a device address, for 30 days. It can send a friend request, which the person sees and declines like any other |
