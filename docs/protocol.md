# Burrow wire protocol

What goes between Burrow devices: labels, derivations, numbers and the rules a compatible implementation must follow. The Rust types named here are the reference for field layout. Why things are this way: [design.md](design.md).

General rules:

- Everything is [postcard](https://docs.rs/postcard), decoded strictly: trailing bytes make a value malformed.
- Every format says its version (handshake suites and capabilities, envelope `version`, item `version`, record format byte, room record `version`, a linked circle's leading u16 format, now 1). A reader refuses a version it does not know.
- `derive(suite, label, parts)` is below. `derive_key(label, x)` is plain BLAKE3 `derive_key`. `‖` is concatenation. "Day" is Unix time / 86400, as u64 big-endian where it is hashed. "Ahead" limits are one day (`SKEW`) unless said.

## Suite 1

Code: `crates/burrow-suite`. Vectors: `tests/vectors/` (X-Wing's own, ML-DSA-65 examples and Wycheproof cases, frozen suite 1 data every release must still read). Values carry their suite as `Tagged { suite: u16, bytes }`. `SUITES` lists what a build speaks, best first, `FLOOR` the lowest accepted.

| Part | Algorithm |
| --- | --- |
| KEM | X-Wing (ML-KEM-768 + X25519), 32-byte seed |
| Signature | ML-DSA-65 (hedged, empty context) and Ed25519 over the same message, both must verify, both keys from one 32-byte seed. Message: `"burrow hybrid signature" ‖ suite (u16 BE) ‖ len(context) (u64 BE) ‖ context ‖ message` |
| AEAD | ChaCha20-Poly1305, nonce = 32 zero bits ‖ u64 counter |
| Hash, KDF | BLAKE3. `derive(suite, ctx, parts)` = BLAKE3 `derive_key` under `"burrow suite <n> <ctx>"` over each part prefixed by its length (u64 BE) |
| Seal to a KEM key | encapsulate, key = `derive(suite, "seal", [shared, context])`, counter 0, context as associated data |

Every X-Wing shared secret goes through a label of its own before it keys anything (`"seal"`, `"item key"`, `"p2panda seal"`, `"burrow sc-ake ext"`), and every signature carries its context, so nothing made for one use is valid in another.

| Signature context | Over |
| --- | --- |
| `"device list"` | a device list, by the identity key |
| `"rollover"` | a rollover, by old and new identity keys |
| `"handshake listener"`, `"handshake dialler"` | `transcript ‖ ProofBody` |
| `"burrow item"` | an item's signed fields |
| `"moment note"` | a `NoteBody` |
| `"group entry"` | a group entry `Body` |
| `"p2panda signature"` | a group prekey and its lifetime |
| `"burrow sc-ake"` | an SC-AKE session id |

## People and devices

Code: `src/identity.rs`, `src/circle/`.

| Thing | Definition |
| --- | --- |
| Root | 32 bytes, on the keeper and in the recovery phrase (24 BIP 39 English words). Moving the keeper role hands the same root over (Linking). New identity keys are a rollover |
| Person id | `derive(suite, "person", [identity key])`, written as lower-case base32 of `suite (u16 BE) ‖ hash` |
| Device | signing key, KEM key, iroh key. The iroh key is only an address |
| `DeviceList` | devices (signing key, KEM key, endpoint id, label, added), `version` (1, then +1), hash of the previous list `derive(suite, "device list", [list])`, issue time, keeper endpoint id (must be listed). Signed by the identity key. At most 12 devices (`MAX_DEVICES`), labels at most 64 bytes, else it does not verify |
| A list follows a known one | version exactly one higher, names the known list's hash, issued at most a day ahead and not more than a day before the known one. A list further ahead is taken only with every list between (`ListsWanted`). Devices keep the last 64 lists of their person. Readers keep the newest per person and refuse devices it leaves out |
| `Rollover` | old key, new key, time, signed by both. Followed when the old key is the one on the kept list, the keys differ, the time is within a day of now and not over a day before that list. The first followed wins, the old person's lists are refused after |
| Invite link | `<scheme>://friend/<person id>/<endpoint id, z-base-32>/<ticket, lower-case base32>` |
| Ticket | random secret, lives 7 days (`TICKET_LIFE`): find the person's devices and send one request. Reused while over half its life is left |
| Finding secret | the person's, given to friends only after acceptance. Remade whenever a friendship ends and sent to remaining friends (`Keys`) |
| `Keyed { version, count, secret }` | every secret shared beyond one device. `version` = owner's signed list version when made. Taken only if `version` is at most the owner's list the receiver has verified. Keep the larger `(version, count, secret)`. `count` orders finding secrets within one list version, saturating |
| Pair secret | `derive(suite, "pair", [first half, second half])`, halves ordered by person id, one made by each friend. Until both halves are there, letters and seed tags wait |
| On device removal | the keeper, in the same change, makes a new finding secret and a new half per friend at the new version. The removed device's halves are at most the old version, so they lose. The other side's half is theirs and does not change |
| After a rollover | the mover makes a new finding secret and halves and forgets friends' halves; friends forget the mover's; both exchange new ones |
| Recovery secret | signer seed `derive(suite, "recovery signer", [root])`, sealing key `derive(suite, "recovery seal", [root])`. The recovery key friends get is the seed's Ed25519 public key plus the sealing key |

Only the keeper computes the recovery key. It goes to the person's other devices in `Bonds` (with the person id, so a pre-rollover key is not taken), to friends in Request, Accept and Keys, and each device keeps friends' keys with the friendship (cleared when a rollover is taken). The device that signs a rollover, and a recovered device, keep an announcement `(old recovery secret, new person, rollover hash, until)` for 30 days (`src/circle/recovery.rs`), shared in `Bonds`, and every holder publishes the `recovery` record. A recovered device also keeps its recovery rollover and old secret 30 days to answer `Rejoin`, and meanwhile lets in devices it does not know.

## Connections

Code: `src/session.rs`, admission in `src/node/`.

ALPN `h3`. The dialler opens a bidirectional stream for the handshake, framed as u32 BE length ‖ bytes, at most 256 KiB.

1. Dialler: `Hello { protocol: 2, suites, shares }`, one ephemeral KEM key per offered suite, best first.
2. Listener: picks the best common suite at or above its floor, encapsulates, answers `Reply { choice: Choice { suite, suites, ciphertext }, proof }`. `transcript = derive(suite, "transcript hello", [zero, hello, choice, exported, dialler endpoint, listener endpoint])`, `exported` being 32 bytes of TLS keying material (label `"burrow handshake"`, empty context). `handshake = derive(suite, "handshake", [shared, transcript])`. `proof` is the listener's `Proof` without its list, sealed under `derive(suite, "listener proof", [handshake])`, counter 0, transcript as associated data.
3. Dialler: checks the listener picked the best common suite, opens and checks the proof, extends the transcript (`"transcript listener"`), sends its proof sealed with `"dialler proof"`.
4. Listener: checks it, extends (`"transcript dialler"`), and if it admits the dialler sends `Option<DeviceList>` sealed with `"admitted"`, finishes the stream, extends (`"transcript admitted"`). Silence means refused, so the listener's person is shown only to an admitted dialler.

`Proof { body: ProofBody { device, list, capabilities, purpose, invited }, signature }` holds when the device is the QUIC peer, its keys and its list's key are of the chosen suite, the signature verifies, and the list (if any) is signed by its person and names this device with these keys. A device with no list is not yet part of a person, and only linking accepts it.

| Field | Values |
| --- | --- |
| `purpose` | `Friends`, `Room`, `Link`, `Blobs`, `Recover`, `Group` |
| `capabilities` | feature name to version: `friends`, `profiles`, `rooms`, `link` (2), `blobs`, `groups`, `wire` and `wire-oldest` (the wire version this app speaks and the oldest it still speaks, now 3 and 2; missing means 1, from before versions). Two apps are compatible when each one's `wire` is at least the other's `wire-oldest`; a room host refuses an incompatible guest (`DENIED`, "update the app to join this room") and a guest does not join an incompatible host |
| `invited` | `derive(suite, "invited", [ticket, transcript])` at the dialler's proof, set only when holding an invite. Shows the ticket without giving it away and cannot be replayed |

Admission for `Friends`: own devices, a friend's device (by person, or listed on a friend's list, as after a rollover), a person this side asked to be friends, or a live ticket via `invited`. Everyone else is refused before the listener's list is sent. `ListsWanted` is answered only for own devices and friends.

Rate limits: 30 new connections a minute per source (an IP, an IPv6 /64, or for relayed ones the endpoint), counted again by endpoint after QUIC. Own and friends' devices get a pool of 16 handshakes and 15 s each, others share 32 and get 5 s. QUIC keeps alive every second and idles out after 15 s.

Session keys: `derive(suite, "dialler to listener", [handshake, transcript])` and `"listener to dialler"`, each side sending with its own. `binding = derive(suite, "binding", [handshake, transcript])` binds tokens to a session.

| Channel | Format |
| --- | --- |
| Stream frame | `flag (u8) ‖ sealed`, key `derive(suite, "stream", [direction key, QUIC stream id (u64 BE)])`, counter = frame index from 0, flag as associated data. Flag 0 data, 1 end. No end frame means cut. Frames at most 1 MiB (`MAX_FRAME`) |
| Datagram | `counter (u64 BE) ‖ sealed` under `derive(suite, "datagram", [direction key])`. Dropped if it does not open, if seen, or over 128 behind the newest |

A session is checked against the circle as it is now. Anything that changes a friendship or releases something private (removal, finding secret, letters, items, pushes, holds, drops, blobs) goes only to a device on its person's current list whose person is a friend, or to an own device. When a friend's or one's own list drops a device, or a friend is removed, every session with such a device is closed with code 3. `ListsWanted`, `Lists` and `Rollover` stay open to any session, since they carry only signed lists.

## A person's own devices

Code: `src/circle/bonds.rs`, `src/node/own.rs`, `src/node/keeper.rs`.

- A device takes a sibling's newer list if it follows its own, or after `ListsWanted` fills an unbroken chain, and only if the list still names it with its own keys. A sibling with an older list is let in while the newest list names it. A sibling the newest list drops gets the later lists (`Lists`) and the session closes; a device that takes a list without itself refuses to send.
- Only the device the newest list names as keeper signs a list or a rollover, and never a list without itself.
- Shared across the person's devices: finding secret, live tickets (use limit, who used them, revoked), blocks and mutes, own profile, friends (name, list, both halves, the friend's finding secret, recovery key), moves, pending rollovers, recovery announcements, tombstones of ended friendships. Per device: queued items and letters, held items, push targets, what it told whom.
- Stamps are `{ at: Unix seconds, nonce: u64 }`, refused over a day ahead. A tombstone is later than the friendship it ends, a friendship made again later than its tombstone. Tombstones never expire.
- `Bonds` (kind 23) carries all of it, split under a size budget, on every meeting and every change. Merge: each `Keyed` by its rule (own half and finding secret bounded by one's own list, a friend's by the friend's list), name, membership and profile by later stamp, tickets as a union (users as a union, revoked if either side revoked), block or mute by later stamp, a tombstone removes a friendship stamped earlier. Secrets from a sibling are taken only under list versions one's own signed list allows. Taking keys or lists never rotates anything.
- `BondsWanted` asks for friendships missing or with a newer list there. `Bonded` entries are taken only for a list its person signed, issued at most a day ahead. A friend's newer list from a sibling is taken only if it follows the one held, else fetched from the friend (`ListsWanted`).
- A device that has not met a sibling for over a week waits up to 20 s for one before publishing its address.
- Pending rollovers: a device keeps only the chain leading link by link to the person's current identity, at most four, and records which friends followed. A friend who has not followed gets the whole chain, oldest first, from any of the person's devices, once it is a friend (not on an invite alone).

## Linking a device

Code: `src/link.rs`, `src/node/links.rs`.

The new device makes a 10-character code from `ABCDEFGHJKLMNPQRSTUVWXYZ23456789`. QR: `<scheme>://link/<code>/<EndpointAddr, postcard, lower-case base32>`. A typed code is found through a `room` record under Argon2id of the code with topic `burrow device link`. The keeper dials with purpose `Link`; the new device admits only a device that shows a list. Each message is a `LinkMessage` on its own unidirectional stream. `code secret = derive_key("burrow link code", code)`.

| Step | From | Message and rule |
| --- | --- | --- |
| 1 | keeper | `Token(derive(suite, "link keeper", [code secret, binding]))` |
| 2 | new | `Token(derive(suite, "link device", ...))`. Wrong or missing within 10 s ends the session. After one keeper's token checks out no other keeper is let in. The offer ends after 10 min |
| 3 | both | show four BIP 39 words from `derive(suite, "link words", [binding])`, 11 bits each |
| 4 | new | `Confirmed`, once the person confirmed on it |
| 5 | keeper | after its own confirm and `Confirmed`: `Grant { list, finding, keeper, pages, digest }`, then `Page { number, page }` from 0. The list is the next one, with the new device and still this keeper. Pages: the `Bonds` parts, friends' lists as `Bonded`, then the person's earlier lists as `Lists` oldest first (the unbroken chain to the new list, at most 63), frozen at the grant. `digest` = BLAKE3 over each page's length (u64 BE) and encoding. The new device checks the list names it with its keys and is signed by this person, pages in order, the digest, and that earlier lists chain; then merges as `Bonds` |
| 6 | new | `Live`, once the app saved the state. If the grant or a page fails, or no `Live` in 5 min, the keeper signs a list without the device and reports failure |
| 7 | keeper | only when the role moves: signs the next list naming the new keeper, takes it itself, then sends `Keeper { list, root }` and signs nothing after. The new device checks the root is its person's and the list follows and names it, the app saves the root, then it answers `Taken`. The old keeper deletes the root on `Taken`; without it in 10 min it reports so and still does not sign |

A keeper links one device at a time. There is no transfer id: a failed link starts over. A device waiting for its grant publishes nothing and sends no `Bonds`.

## Messages

Code: `src/messages.rs` (`Wire`, `Message`).

One message per unidirectional stream, one frame: `Envelope { id: u64, kind: u16, version: u16, body }`, at most 65 KiB (`MAX_MESSAGE`). `id` is random, kept on resend; a receiver drops an id among its last 1024. Unknown kinds or versions are skipped. Request, Accept and Decline come from anyone, Accept and Decline count only after this side's request, Request only with a valid list and live ticket. Everything else is read only from friends' listed devices (and own devices where said).

| Kind | Name | Ver | Body and rules |
| --- | --- | --- | --- |
| 1 | Request | 5 | `(name, ticket, half: Keyed, recovery, reply)`. `reply` is a fresh secret: while the request is open the asker's devices publish addresses under it |
| 2 | Accept | 4 | `(name, finding: Keyed, half: Keyed, recovery)` |
| 3 | Decline | 1 | empty |
| 4 | Remove | 1 | empty |
| 6 | Profile | 1 | `(name, Avatar)`, avatar `Animal { name }` or `Picture { hash }`; read only, as no fields (sent by 0.32 and older) |
| 7 | PictureAsk | 1 | BLAKE3 hash |
| 8 | Picture | 1 | `(hash, bytes)`, at most 64 KiB |
| 32 | History | 1 | app bytes between one person's own devices, taken only from an own device: `Digests { (conversation, count, digest)…, answer }`, `Ids { conversation, ids, last }` (each id with its retracted flag and edit time), `Entries { conversation, entries }`, `Forgotten { conversation, cleared, ids }`, `Reads [(conversation, id)…]` (this device's read position, sent on meeting and after reading) (deleted for this person: entries sent before `cleared` and these ids, kept 4,096 per conversation and never taken again). A digest is the first 16 bytes of BLAKE3 (derive key "burrow conversation digest") over the sorted (id, retracted, edited) states, each id prefixed by its length. On meeting, each side sends `Digests` (`answer`: send yours back); for each conversation whose digest differs, the other side sends all its ids (2,048 per part) and gets back the entries whose state it lacks (about 48 KiB per part); a retraction or a later edit replaces an older state. Each side also sends its `Forgotten` marks on meeting |
| 9 | Rollover | 1 | `(Rollover, DeviceList)`. Sent to every friend and again on meeting one who lacks it, oldest first. Delivered only on `Followed` |
| 10 | Item | 1 | an `Item` (Items), from a friend's or own device |
| 11 | Lists | 1 | own person's lists, oldest first |
| 12 | ListsWanted | 1 | `after`: the version known. Answered with every later list in `Lists` of at most half a message each |
| 13 | Keys | 4 | `(finding, half, recovery)`. At session start, after either changes (once per session), and after answering `ListsWanted` |
| 14 | Letters | 1 | letters handed directly to a connected friend |
| 15 | LettersRead | 2 | `(device, up_to)`: the sending device and the highest number read from it. Another device of that person ignores it |
| 16 | Followed | 1 | the person id now followed, after taking a rollover |
| 17 | Hold | 1 | `(tag, Item, blobs)`: keep this for the friend it is for. Blob refs are hashes and sealed sizes. From friends only |
| 18 | SeedWanted | 1 | tags, at most 1024 per message |
| 19 | Seeded | 1 | items held under those tags, messages at most 48 KiB |
| 20 | Drop | 1 | (tag, item id) pairs a holder may let go, from the friend who handed them |
| 21 | Push | 1 | up to four `PushTarget`s, public https only. On meeting and on change, to friends and own devices. Empty clears |
| 22 | Took | 1 | ids of items the device's app has kept, now or before. Only this counts as delivered: until then the item is handed over (and given to the app) again at every meeting, and holders are used only for devices it could not be handed to |
| 23 | Bonds | 3 | own devices only (above) |
| 24 | BondsWanted | 1 | person ids. Own devices only |
| 25 | Bonded | 1 | `(Summary, DeviceList)` pairs. Own devices only |
| 26 | Rejoin | 2 | `(name, half, recovery, proof, reply)` from a friend who followed a recovery, over `Friends`. `proof = derive(suite, "rejoin", [old recovery signer key, old sealing key, binding])`. A device recovered in the last 30 days takes it from a non-friend whose proof checks as an open request under that name. The friend takes the answering Accept only from the person it followed to |
| 27 | Group | 1 | `GroupWire` (Groups). May be up to 1 MiB + 4 KiB |
| 28 | Pointers | 1 | `(record public key, Signed)` pairs, at most 32: `address` records under a finding secret. A device sends its own on every session with a friend or own device and when its address changes. Taken only from those, signature checked, highest `seq` per key kept 2 days, at most 1024 |
| 30 | Names | 1 | `(device endpoint, name, stamp)` for this person's devices, sent with `Bonds` to own devices. Taken only from an own device, only for devices on the current list, names up to 64 bytes, newest stamp wins |
| 31 | Colors | 1 | `(device endpoint, color or none, stamp)`, as `Names`: own devices only, current list only, colors 1 to 32 bytes, newest stamp wins |
| 33 | ReceiveKey | 1 | `ReceiveKey { device, made, kem, signature }`: this week's X-Wing key for items to this device, signed by the device under `"burrow receive key"` over `(device, made, kem)`. Sent on every session with a friend's or own device and when it changes; taken only from that device, newest `made` wins, at most a day ahead |
| 34 | Reach | 1 | the relay URLs this device reached on its last check (HTTPS `/ping`), each with its time in milliseconds, as `(url, ms)` pairs, fastest first, at most 32 (before 0.26: URLs only). Sent on every session with a friend's or own device and when it changes; kept only from them |
| 35 | Mailboxes | 1 | the sender's mailboxes for this friend, at most 8: `{ link, boxes: [(day, box id)] for 30 days, token key }`; an empty list withdraws them. Sent to friends on every session and when the list changes |
| 36 | Notes | 1 | to own devices only, on every session and on each change: own profile fields `(stamp, fields)`, per friend and key `(stamp, value?)`, each friend's profile as last heard `{ stamp, name, picture?, fields }`, and app settings `key -> (stamp, value?)` (at most 64, 4 KiB each); newest stamp wins per entry |
| 38 | Sent | 1 | to own devices only, on every session and when a mark is raised: `(item id, { with, reach: Held \| Delivered, at })`, at most 256, newest kept; a mark only moves up. Also carried in own state (item kind 5) |
| 40 | Presence | 1 | `Offline`, `Online`, `Active { activity, room }`: `activity` is the app's bytes, opaque to Burrow; `activity` and `room` at most 1 KiB together (`MAX_ACTIVITY`), larger is dropped. Kind 5 (`Playing { title_id, game, room }`, 0.39 and older) is no longer read |
| 39 | Holding | 1 | item ids a holder (a friend that took a `Hold`) has stored; the sender marks them held for the friend it handed them for |
| 37 | Profile | 1 | `(name, picture hash?, fields)`; fields are `<app>.<name>` keys, at most 32, 1 KiB in all. Replaces kind 6 `(name, Avatar)`, which is still read (as no fields) |
| 41 | Mail | 1 | email entries `[{ device (endpoint id), address, key (32 bytes), at }]`, at most 1024: to a friend those of the sender's own devices, to an own device also every friend's it knows. Sent on every session, when the friendship completes and when the sender's own address changes. Taken only for devices on the friend's list (from a friend) or on the own list or a friend's list (from an own device), never for the receiving device itself; newest `at` wins, at most a day ahead; an empty address withdraws one. Older apps skip the kind (no `WIRE` bump) |
| 42 | Seen | 1 | to own devices only, on every session: `[(device id, unix seconds)]`, at most 1024, the sender's own entry being now: when the sender last had a session with each device. The receiver keeps the newest per device, ignoring its own entry and any more than a day ahead. Also carried in own state (item kind 5, `Part::Seen`, times rounded down to the hour). Older apps skip the kind (no `WIRE` bump) |
| 43 | RoomAsk | 1 | `ask` = `derive_key("burrow room ask", room secret)`: who hosts this room? Sent on every open friend and own-device session while a room is looked up, at the same time as the boards; the first answer or board record wins, after at most 8 s |
| 44 | RoomAt | 1 | `(ask, host EndpointAddr)`: the answer from a device that hosts the room (its own address) or is in it (the host's id and the addresses it knows); only to and from friends and own devices. A wrong answer costs a failed join: the host must prove the room secret. Older apps skip both kinds (no `WIRE` bump) |
| 29 | PointersWanted | 1 | record keys, at most 32, answered with `Pointers`. A device that cannot reach someone asks connected friends for today's and yesterday's keys and waits 2 s while also asking the boards |

Recover purpose: a friend that finds a `recovery` record dials with `Recover`, which shows no list. A device with an announcement, or recovering, admits it, sends its rollover chain (kind 9, oldest first, at most four) and waits for the dialler to close. The dialler follows only if the chain starts at the old person's list as it holds it, each link verifies, the last names the record's person and the chain hashes to the record's hash. Lookups happen at most every 5 minutes per person (`src/node/recovery.rs`).

## Items

Code: `src/items.rs`, `src/node/direct.rs`, `src/node/moments.rs`.

`Item` version 2. Encoded at most `MAX_MESSAGE - 4096` bytes so it fits a `Hold`; a sender refuses to seal a bigger one.

| Part | Definition |
| --- | --- |
| `id` | 16 random bytes |
| `Wrap { ciphertext, key }` | per recipient device, at most 64: X-Wing encapsulation to the device's receive key when the sender holds one at most 10 days old, else to its device KEM key, content key sealed under `derive(suite, "item key", [shared, id, BLAKE3(ciphertext), recipient endpoint])`, counter 0, `id` as associated data. Wraps do not name their device; a device tries each |
| `commit` | `derive(suite, "item commit", [content key])`, checked after unwrapping |
| `body` | `Signed { from, device, to, sent, kind, content, signature }` sealed under `derive(suite, "item body", [content key])`, counter 0, associated data `derive(suite, "item wraps", [id, commit, wraps])`. Signature by the sending device under `"burrow item"` over `(id, wraps digest, from, device, to, sent, kind, content)` |

Taking an item: only over a session with a friend's or own device, drop an id already taken before opening, check the signature against the sender's device on its list, accept only to one's person from a friend or from one's own person to a friend, `sent` at most 45 days old (30 queued + 14 seeded + 1) and at most a day ahead. Taken ids are remembered for that window.

| Kind | Content |
| --- | --- |
| 1, direct message | `Direct { text, reply_to, attachments }`, text at most 16 KiB, at most 16 attachments. Sealed for the friend's devices and the sender's other devices, which queue it for the friend too. Queued at most 30 days and 256 per device, dropped for a removed friend. Attachments come from the sender's devices, then own devices, then friends who have them |
| 2, moment notes | `Note { body: NoteBody { moment (16 bytes), owner, by, device, sent, what }, signature }`, at most 24 KiB per item, `what` = `Post { text, attachments }`, `Comment`, `Like`, `Unlike`, `Delete`. A reader takes a note only if the item's sender is its `by` or `owner`, `Post` and `Delete` only from the owner, and only if it can check the signature against a list it has (own or a friend's) |
| 3, change | `Change { on (16-byte id of a direct message), text }`: `text` replaces the message's text (at most 16 KiB), none retracts it. Sealed like a direct message, own devices included. The app applies it only if the message's author is the item's sender; one that comes before its message waits (at most 256 per conversation, 45 days) |
| 6, profile | `postcard((name, picture hash?, fields))`, the sender's profile after a change, sealed for one friend's devices and handed on like a message (queued, seeded to common friends). Applied only when sent no earlier than the profile the receiver last heard |
| 5, own state | `postcard(Vec<Part>)`, `Part` = `Page(Page)` (the own-device snapshot pages: bonds parts and bonded friends) or `Notes(Notes)` (wire 36's content); from and to this person, sealed for the person's other devices only, split into items of at most 47 KiB. Merged like the live messages it repeats; carried by friends as seeds |
| 4, read | the 16-byte id of the newest message read in the conversation, sealed for the friend's devices only. Sent about a second after reading stops, only when the position advances, and only with read receipts on |

## Seeding

Code: `src/seeds.rs`, `src/node/seed.rs`.

- Tag: `derive(suite, "seed tag", [pair secret, day sent])`.
- A sender that has not reached every recipient device within 3 s (a hand-over still under way counts as not reached) sends `Hold` to at most three friends with live sessions, and they answer `Holding`. An own device that answers `Took` for a copy that still waits for the friend also counts as holding it; so does a mailbox that took a deposit.
- A holder keeps it in its blob store if policy allows: per friend at most 64 items and 4 MiB of items, attachments within the per-friend cap, expiry at most 14 days. Over limits the friend's oldest go first; at 4096 items in all the friend holding most loses its oldest. It fetches the attachments from the sender over `Blobs`.
- On meeting a friend, a device sends `SeedWanted` with the tags of all its other friendships for the days since it last asked that friend (at most 14). The asker checks each `Seeded` item as if from the sender.
- When every recipient device answered `Took`, the sender owes each holder a `Drop`, sent on next meeting.
- Own state (item kind 5): on meeting a friend, and whenever the own state changes while friends are live, a device hands that friend its current own-state items under the tag `derive(suite, "seed tag", [derive_key("burrow own seed", finding secret), day])`; again after 7 days if unchanged. Each part has a fixed id per device and part number (`derive_key("burrow own slot", finding secret ‖ endpoint id ‖ part (u64 BE))[..16]`), so a newer copy replaces the older one at the holder. Every `SeedWanted` also carries the own tags for the asked days.
- A holder that gets a `Hold` for an id it already holds from the same friend replaces it; from another friend it refuses it.
- Items waiting for one's own devices (notes to oneself, copies of sent messages) are handed to live friends under the own tag, the same way.
- On meeting a friend, a device also hands it every item not yet taken (`Took`) by a friend it has no live session with, and when a hand-over to a friend's device fails it hands the items to live mutual friends.

## Attachments

Code: `src/attachments.rs`, `src/node/blobs.rs`.

- A file is sealed under a fresh 32-byte key in 64 KiB chunks: chunk `i` under `derive(suite, "attachment chunk", [key])`, counter `i`, associated data one byte (1 for the last chunk, else 0) so a truncated file does not open. The concatenation is one iroh-blobs blob. `Attachment { hash, key, size, name, mime }` travels only inside an item.
- Fetch over a `Blobs` session, then the iroh-blobs protocol on the same connection. The listener admits own devices, friends' current devices and members of shared groups. It serves own devices anything; a friend only a blob it was sent or sent, or one held for seeding that was fetched from the friend who handed the item, to a friend asking with a matching tag; a group member only a blob named in a shared group's entry. Handing over an item grants its sender nothing. Multi-hash requests, observe and push are refused.
- The fetcher stops past the sealed size the record implies, verifies while streaming, checks the final size, and keeps nothing from a failed fetch.

## Groups

Code: `src/groups/` (`entry.rs`, `wire.rs`, `keys.rs`, `state.rs`, `seats.rs`), SC-AKE in `vendor/p2panda-encryption/src/two_party/sc_ake.rs`.

- Group id: `derive(suite, "group", [creator endpoint id, 16-byte nonce])`, nonce in the first entry.
- `Entry { body, signature }`, signed under `"group entry"` over `Body { version: 1, group, author, device, sent, deps, content }`. `author` is the seat (person id it was added under). `deps` are the auth heads seen, sorted `(device, seq)`, empty for the first entry. At most 1 MiB. Signature checked against the seat's list (the first entry's own list; for `Devices` the old or new list; for `Moved` of the writer's own seat also the new person's). Not stored over a day ahead.
- `Op { seq, change, secret, shared, direct }`: `seq` from 1 without gaps, the secret id it hands out, the secret ids its welcomes carry, DCGKA direct messages. `change`: `Create { nonce, members }`, `Add { person, role }`, `Remove { person, seen }`, `Role { person, role, seen }`, `Devices { person }`, `Moved { seat, chain, person }`, `Prekey { bundle }`, `Rotate`. `Person { list, bundles }`: the signed list and prekey bundles for any of its devices (wire 3; before, for all of them). A group's devices are the listed devices of its seats whose bundle it holds. `seen` is the cut, at most 12 `(device, data number)` pairs, counted in `Role` only when the role cannot post. `chain` is 1 to 4 `(Rollover, DeviceList)` links. Roles `Reader`, `Member`, `Inviter`, `Admin`.
- `Data { number, after, secret, nonce, ciphertext }`: number from 1, `after` = seq of the device's last op, secret id = SHA-256 of the secret, 24-byte nonce, `ciphertext = commitment ‖ XChaCha20-Poly1305(secret, payload, nonce, ad = commitment)`, `commitment = derive(suite, "group data commitment", [secret, nonce])`. Payload at most 48 KiB: `Info { name }`, `Message { text, reply_to, attachments }`, `Post`, `Comment { on, text }`, `Like`, `Unlike`, `Delete { on }` (author only), ids as `(device, number)`.
- Data payloads: `Info`, `Message`, `Post`, `Comment`, `Like`, `Unlike`, `Delete` (moments), `Retract { on }`, `Edit { on, text }`, `Read { up_to }`. A member's app applies `Retract` and `Edit` only to messages whose author is the entry's author; `Read` is the author's read position.
- Apply one device's ops in `seq` order once their `deps` are applied. Open data once `after` is applied and the secret is held. Refuse data above a cut of its seat unless the cut's op is an ancestor of its `deps`. Refuse an entry whose `deps` name anything but accepted `Create`, `Add`, `Remove`, `Role`. Keep a carried secret only if dated at most a day after the entry's `sent`. Rotate after a day, keep data and secrets 30 days. At most 64 people, 4096 pending entries.
- Keys: an op that makes a secret (create, remove, a list that drops a device, rotate) hands it over 2SM to the current devices in the same entry; an add hands the newcomer's devices every secret still kept. `Devices { person }` is for the seat holding `person`, written by any member: it applies with a newer list, or with the same list and bundles. A member writes it for its own seat when the keeper is not in the group or not connected, and for another seat that has no device in the group yet; each device does so when it joins a group and when bundles or lists change. Two devices that heal at once each write a `Rotate`, and both are read.

`GroupWire` (message kind 27): `Have { group, ops, data }` (per device the highest gapless `seq`, and the highest data number with the gaps below; answered with every entry above or in the gaps), `Entries` (at most 1 MiB), `Hello { group, token }`, `Prekey(bundle)`.

- Prekey bundles go to own and friends' devices on session open and new friendship, kept only if the identity key is the sender's device KEM and signing key. Prekeys live 180 days, replaced after 30.
- Friends and own devices use their ordinary session. Others dial with `Group`: admitted only if on the current list of a member of one of the listener's groups, then the first stream is `Hello { group, token }`, `token = derive(suite, "group member", [derive(suite, "group member key", [group id, secret]), binding])` over one of the two newest secrets, else closed with code 3 within 10 s. Such a session carries only that group and closes when the device leaves it.
- On session open both sides send `Have` for shared groups, and a device sends `Have` to every member device at start and on catch-up. New entries go to every member device; entries first received are passed to member devices already in session. Entries for an unknown group are taken only from own devices and friends; lacking its first entry, or on a `Have` for it, a device answers with an empty `Have`.
- Each device publishes its `address` record under `derive(suite, "group address", [group id, newest secret])`; a dialler looks under both newest secrets it holds.

SC-AKE, A owning the prekey, B opening the channel:

1. A: long-term `lpk_A = (ek_A, vk_A)` (device KEM and signing keys). Prekey `(ek_T, dk_T) = KEM.Gen()`, publishes `(ek_T, lifetime, σ_A = Sign(sk_A, ek_T ‖ lifetime))`.
2. B: checks `σ_A` and lifetime, `(K, C) = Encap(ek_A)`, `(K_T, C_T) = Encap(ek_T)`, `sid = id_A ‖ id_B ‖ lpk_A ‖ lpk_B ‖ ek_T ‖ C ‖ C_T`.
3. `K_1 = Ext(K)`, `K_2 = Ext(K_T)`, `k ‖ k̃ = F_{K_1}(sid) ⊕ F_{K_2}(sid)`, `|k̃|` = B's signature length.
4. B: sends `(C, C_T, c = Sign(sk_B, sid) ⊕ k̃)`, keeps `k`.
5. A: decapsulates, recomputes, recovers and checks `σ_B` under `vk_B`, keeps `k`.

| Piece | Instantiation |
| --- | --- |
| KEM, wKEM | X-Wing |
| Sign | suite 1 hybrid signature, context `"burrow sc-ake"` |
| `id` | `derive(suite, "p2panda public key", [lpk])`, `lpk` = KEM key and signing key, each length-prefixed |
| `Ext(K)` | `derive(suite, "burrow sc-ake ext", [K, C, lpk encapsulated to])` |
| `F` | BLAKE3 keyed XOF under `K_1` or `K_2` over `"burrow sc-ake prf"` and `sid`, giving 32 + 3,373 bytes |
| Later 2SM messages | X-Wing + ChaCha20-Poly1305 via `"p2panda seal"`, senders authenticated by the signed entry |

## Rooms

Code: `src/room/`.

- Secret: `derive_key("burrow room secret", Argon2id(passphrase with whitespace collapsed and lower-cased, salt = derive_key("burrow room salt", topic), 64 MiB, 3 passes, 1 lane))`.
- A guest dials with `Room`. Admitted only while hosting, and only if the host has the whole chain to the guest's list.
- The host publishes a `room` record every 20 min, keys from `derive_key("burrow room host signer" | "burrow room host seal" | "burrow room host secret", room secret)`. A guest that cannot reach the host and has no finding secret for it dials the record's address if it names the same device.
- Guest's first uni stream: `0 ‖ Hello { name, token }`, `token = derive(suite, "room token", [room secret, binding])`. The host closes with 17 on a wrong token, no hello in 30 s or a full room, 16 when the room closes; the guest does not redial after either. Any other close (0 on shutdown, timeout) redials with a growing wait (250 ms to 4 s), via the record if the address changed.
- Host: `0 ‖ Roster { members, you, token, host }` on a uni stream, again on every change. `token = derive(suite, "room host token", [room secret, binding])`; `host` is its signed list, which must name the device reached, and that device must not be left out of a newer list the guest holds for that person. On every join and reconnect the guest waits up to 30 s for the first roster, drops earlier streams, sends only its Hello, and leaves on a wrong or missing token. The host opens a guest's roster stream before its lines stream, so the guest never waits on a stream that stays open; before 0.41.1 the order was left to the host's scheduler.
- Lines: a guest sends `0 ‖ Say { text }` (at most 512 bytes). The host numbers each line, keeps the last 20, and writes `Line { seq, slot, name, text, sent }` frames on one uni stream per guest that starts with the frame `2`, the backlog first. A guest drops a `seq` it already showed. Older guests never finish reading that stream and skip it.
- Host: `0 ‖ Paths([(slot, rtt, relay host)])` on a uni stream, its measured path to each guest, every 3 s when a round trip moved by more than 5 ms and a fifth, or a path or the set changed. Guests take it only from the host; older guests fail to decode it and skip it.
- Slots: host 0, guests from 1, 65535 everyone. A slot is kept 60 s (`KEEP_PLACE`), also across a host restart.
- Datagrams: `slot (u16 BE) ‖ data` (to host: target slot, from host: source slot). Too big for the path: uni stream `1 ‖ slot ‖ data`.
- Member streams: bidirectional, first frame `Open { to }` from a guest or `Opened { from }` from the host, forwarded frame by frame.

## Records

Code: `src/records.rs`, `src/board/` (`dht.rs`, `nostr.rs`, `pkarr.rs`), `src/lan.rs`, `src/gossip.rs`.

Each record is a BEP 44 mutable item. Ed25519 signer and 32-byte sealing key are `derive_key("burrow <kind> signer" | "burrow <kind> seal", material)`. Value: `nonce (24) ‖ XChaCha20-Poly1305(seal key, format (u8, 1) ‖ length (u16) ‖ value ‖ zeros, ad = record public key)`, padded to 930 bytes. `seq` = writer's clock in seconds × 1,000,000 plus a random offset, above its previous one; readers ignore items over a day ahead. Read as a DHT client, republished every 45 min ± 20% (nodes drop them after about two hours), and on any change to addresses or the secrets they are under. Readers look under today's and yesterday's key. A failed dial to a known device looks it up under its finding secret and tries once more.

| Kind | Material | Value |
| --- | --- | --- |
| `address` | finding secret, live ticket, open request's reply secret, or group address key ‖ day ‖ endpoint id | `EndpointAddr`, addresses dropped until it fits |
| `door` | live ticket ‖ day | endpoint ids of the person's current devices, at most 16 |
| `letter` | pair secret ‖ day ‖ sending endpoint id | the sender's last three unread `Letter { number, sent, body }` to that friend, body at most 240 bytes. Readers drop letters over 30 days old |
| `code` | friend code (10 bytes) ‖ day | `Card { version: 2, person, device, ticket, name, fields, signature }`, signed by `device` over `("burrow friend card", code, day, person, device, ticket, name, fields)`; readers check today and yesterday |
| `room` | Argon2id output for a room (Rooms), or for a link code with topic `burrow device link` | `RoomRecord { version: 1, host, opened, signature: None }`, ignored after a day |
| `recovery` | signed by the old recovery seed, salt = day (u64), sealed with the old recovery sealing key | `(1, new person id, derive(suite, "recovery rollover", [rollover and list]), EndpointAddr)`, daily for 30 days by each of the new person's devices. Friends look today and yesterday at most every 5 min |

A letter standing in for a direct message has the body `0xB7 'D' ‖ message id (16 bytes) ‖ text`; 0xB7 never starts UTF-8 text, so plain letters cannot look like one.

Letters: each sending device numbers its own and publishes them under its own key until `LettersRead`; readers read every device on the friend's list and remember numbers per device, so a letter shows once.

Nostr (kind 30078, `src/board/nostr.rs`): `d` = `hex(derive_key("burrow nostr tag", signer public key [‖ len(salt) (u64 BE) ‖ salt]))`, author key `derive_key("burrow nostr author", sealing key ‖ signer public key [‖ len(salt) ‖ salt])`, content `base64(postcard(Signed { seq: i64, value, signature }))`, the signature being the record's Ed25519 over `postcard(("burrow record", salt: Option<bytes>, seq, value))`. Readers ask for that author and `d` tag (at most 16 events), drop other authors, keep the highest valid `seq` across the DHT and all relays. Successive events for a record are stamped at least a second apart (relays keep one of two same-second events at random).

Pkarr relays (`src/board/pkarr.rs`, [relay API](https://github.com/pubky/pkarr/blob/main/design/relays.md)): relay key = Ed25519 from `derive_key("burrow pkarr signer", record signing key secret [‖ len(salt) (u64 BE) ‖ salt])`, so salted slots get their own key; records whose readers hold only the signing public key (recovery) do not go to relays. `PUT` and `GET` `/{z-base-32 relay public key}` carry `signature (64) ‖ seq (i64 BE) ‖ DNS packet`: a reply with one answer, root name, class IN, TTL 300, type NULL (10), rdata = the record value as on the DHT. The signature is the relay key's Ed25519 over BEP44's `3:seqi{seq}e1:v{len}:{packet}`; the seq is the same as on the other boards. Packets over 1000 bytes are not sent. A relay answers `GET` with 200 or 404, and `probe` counts only those.

Lobby on Nostr: kind 30078, `d` = `hex(host endpoint id ‖ topic tag)`, `t` = `hex(topic tag)`, NIP-40 expiry at `created + 600`, NIP-13 proof of work, content `base64(postcard(Signed { version: 1, body, signature }))`. A room listed under several topics publishes one event per topic, all with the same `created`.

Lobby on the DHT and pkarr relays (`src/lobby/slots.rs`): slot `i` of a topic (0 to 15) is a BEP44 mutable item, signing key `derive_key("burrow lobby slot", topic tag ‖ i)`, salt `burrow lobby`, seq = the listing's `created`, value = `postcard(Signed { version: 1, body, signature })` as on Nostr with `body.author` = the host endpoint id, at most 1000 bytes. On pkarr relays the slot's signing key and salt give the relay key, as for records.

Mailboxes (`src/mailbox/`, ALPN `burrow/mailbox/1`): one bi-stream per connection, a postcard `Ask` then an `Answer`. `Register([{ owner, tokens, until, signature }])` (owner = ed25519 key from `derive_key("burrow mailbox owner", seed ‖ day)`, box id = `derive_key("burrow mailbox id", owner)`, tokens = `derive_key("burrow mailbox token hash", token)`, signed over `("burrow mailbox register", owner, tokens, until)`), `Deposit { mailbox, token, item }` (item = `len (u32 BE) ‖ postcard(Item) ‖ zeros` to a bucket), `Fetch([{ owner, at, signature }])` (signed over `("burrow mailbox fetch", owner, at)`, `at` within 10 minutes; taking empties the box). A friend's token for a day is `derive_key("burrow mailbox token", token key ‖ day)`, token key = `derive_key("burrow mailbox token key", seed ‖ friend person id)`. Link: `burrow-mailbox:<z32 endpoint id>?relay=<url>`.

Email (`src/mail/`): one mail per batch of items waiting for one device, sent from the sender device's address to the address in the recipient device's entry. Body: `postcard(Vec<Item>)` (at most 256 items), padded as a mailbox deposit (u32 BE length, then zeros up to 1, 4, 16, 64, 256 KiB or 1 MiB), encrypted as an OpenPGP message (SKESK v4, iterated and salted SHA-256 S2K, SEIPD v1, AES-256) with the entry's 32-byte key as the password, ASCII-armored without headers or checksum. Mail: `multipart/encrypted; protocol="application/pgp-encrypted"`, part 1 `application/pgp-encrypted` with `Version: 1`, part 2 `application/octet-stream` (`encrypted.asc`) with the armor; headers `From`, `To`, `Subject: [...]`, `Date`, random `Message-ID`, CRLF lines. A receiver opens only mail whose `From` is an address in an entry it took, with its own entry's key, and deletes every mail it fetched.

LAN: mDNS service `_irohv1._udp.local`, one instance name per finding secret or live ticket: lower-case base32 of the first 20 bytes of `derive_key("burrow lan tag", secret ‖ day (u64 BE) ‖ endpoint id)`. Heard names are kept 2 min; a listener matches the tags of wanted devices for today and yesterday.
