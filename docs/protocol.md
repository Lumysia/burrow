# Burrow wire protocol

What goes over a connection between two Burrow devices, for anyone writing a compatible implementation or reviewing this one. Structures are encoded with [postcard](https://docs.rs/postcard). The plan and the reasons are in [design.md](design.md).

## Suites

A suite is a whole set of algorithms under one number. Keys, signatures, hashes and sealed items carry the number they were made with (`Tagged { suite: u16, bytes }`), so data made under an old suite still reads after a switch as long as the suite is not below the build's floor. Each release lists what it speaks, best first, and raises the floor when an old suite is retired.

Suite 1:

| Part | Algorithm |
| --- | --- |
| KEM | X-Wing (ML-KEM-768 with X25519), 32-byte seed |
| Signatures | ML-DSA-65 (hedged, empty context string) and Ed25519 over the same message, both must verify. Both keys come from one 32-byte seed. The message is `"burrow hybrid signature" ‖ suite ‖ len(context) ‖ context ‖ message` |
| AEAD | ChaCha20-Poly1305, 96-bit nonce = 32 zero bits ‖ a 64-bit counter |
| Hash and KDF | BLAKE3. `derive(suite, context, parts)` is BLAKE3's key derivation under `"burrow suite <n> <context>"` over each part prefixed with its length (u64, big-endian) |

Sealing to a KEM key: encapsulate, `key = derive(suite, "seal", [shared, context])`, encrypt with counter 0 and the context as associated data.

Test vectors: `tests/vectors/` (X-Wing's own, ML-DSA-65 example keys and Wycheproof verification cases, and frozen suite 1 data every release must still read).

Everything decoded from the network is decoded strictly: trailing bytes make it malformed.

## People and devices

- A person's identity key is made from a 32-byte root held only by the keeper device and in the recovery phrase, the root as 24 BIP 39 English words. Other devices hold their own keys and the signed device list. Moving the keeper role hands the same root to the new keeper (see Adding a device); moving the person to new identity keys is a rollover, a separate act.
- A person's id is `derive(suite, "person", [identity key])` with its suite, written as lower-case base32 of `suite (u16, big-endian) ‖ hash`.
- A device has its own signing key, KEM key and iroh key. The iroh key is its address on the network and nothing more.
- A device list names a person's devices (signing key, KEM key, endpoint id, label, when added), carries a version (1 for the first, one more each change), the hash of the list it replaces (`derive(suite, "device list", [list])`), the time it was issued, and is signed by the identity key under the context `"device list"`. A list follows a known one when its version is exactly one higher, it names the known list's hash, and it was issued no more than a day ahead of the reader's clock and not more than a day before the known one. A list further ahead is taken only with every list between, each following the one before: the reader asks the device that showed it (`ListsWanted`) and checks the chain from what it knows. Devices keep the last 64 lists of their person. Readers keep the newest list per person and refuse devices left out of it. A list names at most 12 devices with labels of at most 64 bytes, so a signed list, also inside a rollover, always fits one message; a longer one does not verify.
- A rollover moves a person to new identity keys: old key, new key and the time, signed by both under `"rollover"`. A friend follows it when the old key is the one on the list it keeps, the keys differ, and the time is within a day of now and not more than a day before that list. The first one followed wins; the old person's lists are refused after it.
- Invite links: `<scheme>://friend/<person id>/<endpoint id in z-base-32>/<ticket, lower-case base32>`. A ticket is a random secret that lives seven days: it lets the holder find the person's devices for that long and send them one friend request. A device reuses a ticket while it has more than half its life left.
- The finding secret is the person's, shared by all their devices and given to friends only, after a request is accepted. A person makes a new one whenever a friendship ends and passes it to the remaining friends (`Keys`), so an ex-friend loses track of them from the next day's records.
- Every secret shared beyond one device has one owner, the person who makes it, and carries `Keyed { version: u64, count: u64, secret: [u8; 32] }`, `version` being the owner's signed device list version when it was made. A person's finding secret is theirs. The secret two friends share (`pair`) is `derive(suite, "pair", [first half, second half])` over two halves, one made by each of them, ordered by person id; each person's devices hold their own half and the other's. A receiver takes a `Keyed` only if its `version` is at most the owner's list it has verified (in the same exchange or earlier), and keeps the larger `(version, count, secret)`. So a half or finding secret can never run ahead of its owner's lists, and of two made at the same version (two devices of the owner at once, or a device not yet removed) the larger secret wins, which matters only while that device is still listed. `count` orders finding secrets changed under one list version (a friendship ended), saturating.
- When a device leaves a person's list, the device that signs that list makes a new finding secret and a new half for every friend, all at the new version, in the same change that takes the list. Friends take them with the new list (`Keys`) and nothing new is published under the old pair, which the removed device knows; a removed device's halves are at most the old version, so they lose. The other person's half does not change: that is theirs. A friend away during this learns the new half the next time either side reaches the other. After a rollover, the mover makes a new finding secret and halves and forgets the friends' halves, and friends forget the mover's; both exchange new ones under the new identity. The removed device still knows its person's friends' finding secrets, so it can look up their addresses until each of them makes a new one (when one of their own friendships ends or one of their own devices is removed).

## Connections

Every connection uses the ALPN `h3`, so a QUIC Initial does not name Burrow. Before anything else, the dialler opens a bidirectional stream for the handshake. Handshake messages are framed as a u32 big-endian length and the bytes, at most 256 KiB.

1. Dialler: `Hello { protocol: 2, suites, shares }`, an ephemeral KEM key per offered suite, best first.
2. Listener: picks the best suite both speak at or above its floor, encapsulates to that share, and answers `Reply { choice, proof }`. `choice` is `Choice { suite, suites, ciphertext }` with the listener's own suites. The transcript starts as `derive(suite, "transcript hello", [zero, hello, choice, exported, dialler endpoint, listener endpoint])`, each a separate length-prefixed part, where `exported` is 32 bytes of TLS keying material from the QUIC connection (label `"burrow handshake"`, empty context). `handshake = derive(suite, "handshake", [shared, transcript])`. `proof` is the listener's `Proof`, without its device list, sealed with `derive(suite, "listener proof", [handshake])`, counter 0, the transcript as associated data.
3. Dialler: checks that the listener picked the best suite both offered, opens the proof and checks it, adds it to the transcript (`"transcript listener"`), and sends its own proof sealed with `"dialler proof"`.
4. Listener: checks the dialler's proof, adds it (`"transcript dialler"`), decides whether to let the dialler in, and if so sends its own device list (`Option<DeviceList>`) sealed with `"admitted"`, finishes the stream and adds it (`"transcript admitted"`). A dialler that hears nothing was refused. So the listener's person is only shown to a dialler that has proven itself and been let in.

A listener limits how many connections a source may start a minute: by IP address (an IPv6 address by its /64) for direct ones, by endpoint for relayed ones, and again by endpoint once the QUIC handshake is done. Devices on its own list or a friend's have their own pool of handshakes and 15 seconds to finish one; anyone else shares a smaller pool and has 5 seconds.

A `Proof` is `{ body, signature }`, where `body` is `ProofBody { device, list, capabilities, purpose, invited }` and the signature is the device's, under `"handshake listener"` or `"handshake dialler"`, over `transcript ‖ body`. It holds when the device is the endpoint on the other end of the QUIC connection, its signing and KEM keys and its list's key are of the chosen suite, the signature verifies, and the list (when there is one) is signed by its person and names this device with these keys. A device with no list is one that is not part of a person yet; only linking accepts it.

`purpose` is what the dialler wants: `Friends`, `Room`, `Link` or `Blobs`. `capabilities` maps feature names to versions (`friends`, `profiles`, `rooms`, `link` (now 2), `blobs`), so newer and older builds can tell what the other side does.

`invited` is set only by a dialler that holds an invite: `derive(suite, "invited", [ticket, transcript])` over the transcript as it stands when the dialler proves itself, so it shows the ticket without giving it away and cannot be replayed on another connection. A listener lets a dialler in for `Friends` only if it is one of its own devices, a friend's device (by person, or a device a friend's list names, as after a rollover), a person it asked to be friends, or it shows a live ticket that way. Anyone else is refused before the listener's list is sent. A room host never sends its list in the handshake; it goes in the `Roster`, after the guest has shown the room secret. `ListsWanted` is answered only for the person's own devices and friends.

Every format that leaves a device says its version: the handshake its suites and capabilities, a message its envelope `version`, an item its `version` (which covers its content and the attachments it names), a DHT record its format byte, a room record its `version`, and a circle handed over while linking starts with its format (u16, now 1). A reader refuses a version it does not know rather than guessing.

After the handshake: `dialler to listener = derive(suite, "dialler to listener", [handshake, transcript])`, and `listener to dialler` the same way. Each side sends with its own direction's key.

- **Streams.** Frames: `flag (u8) ‖ sealed`, where the stream key is `derive(suite, "stream", [direction key, QUIC stream id (u64, big-endian)])`, the counter counts frames from 0 and the flag is the associated data. Flag 0 is data, flag 1 the end. A stream that stops without an end frame was cut.
- **Datagrams.** `counter (u64, big-endian) ‖ sealed` under `derive(suite, "datagram", [direction key])`. Datagrams that do not open are dropped, and so are counters already seen or more than 128 behind the newest.

A session is checked against the circle as it is now, not as it was when it opened. Whatever changes a friendship or releases something private (removing the friendship, the finding secret, letters, items, pushes, holds, drops, blobs) is done only for a device that is, at that moment, on its person's current list and that person is a friend, or a device of one's own. When a friend's list drops a device, a friend is removed, or one's own list drops a device, every session that was opened with such a device is closed with code 3. List repair (`ListsWanted`, `Lists`, `Rollover`) stays open to any session, since it carries only signed lists.

## A person's own devices

Each device keeps its person's newest device list. When the keeper changes it, it dials the person's other devices as well as friends. A device that meets one of its own devices showing a newer list takes it if it follows its own, or asks `ListsWanted` and takes it once the lists between form an unbroken chain, and only if the newer list still names it with its own keys. A device showing an older list is still let in while the newer list names it, so it can catch up.

What belongs to the person rather than to one device is kept the same on all of them: the finding secret, live tickets, the friends (name, list, both halves of the pair, the friend's finding secret), who moved where, and tombstones of ended friendships. What belongs to one device stays on it: queued items and letters, held items, push targets, what it has told whom. Each friendship carries a stamp `{ at: Unix seconds, nonce: u64 }`, refused when more than a day ahead; a tombstone carries one too, always later than the friendship it ends, and a friendship made again is stamped later than the tombstone. Tombstones are kept without a time limit, so a device away for any length of time cannot bring an ended friendship back.

When two of a person's devices meet, and whenever this shared part changes on one of them, it sends `Bonds` to its own devices: the finding secret, tickets, moves and tombstones, and a summary of every friendship `{ person, stamp, name, list version, mine, theirs, finding }`, split over several messages under a size budget. The receiver merges field by field: each `Keyed` by the rule above (its own half and finding secret bounded by its own list, the friend's by the friend's list), name and membership by the later stamp, tickets as a union, a tombstone by removing a friendship stamped earlier. It asks `BondsWanted` for friendships it lacks or whose list is newer there, and takes `Bonded` entries (summary and signed list) only for a list its person signed and issued no more than a day ahead. A friend's newer list from a sibling is taken only if it follows the one this device holds; otherwise this device fills the gap from the friend itself (`ListsWanted`). The parts of `Bonds` split friendships, moves and tombstones alike under the size budget. A device takes new secrets from a sibling only under list versions its own signed list allows, so a sibling that has not yet taken the list that removed a device cannot take, or pass on, the keys that came with it. A device that has not met a sibling for more than a week waits up to 20 seconds for one before it publishes its address, so it does not publish under a finding secret that was replaced while it was away. Taking keys or lists this way never rotates anything. Since every meeting sends the whole summary, a device that was away for any length of time catches up without a cursor.

## Adding a device

The new device makes a ten-character code from `ABCDEFGHJKLMNPQRSTUVWXYZ23456789` and waits for its person's keeper. Its QR code is `<scheme>://link/<code>/<its EndpointAddr, postcard, lower-case base32>`; a typed code is found through a DHT record of kind `room` under Argon2id of the code with the topic `burrow device link`, holding the new device's address. The keeper dials it with the purpose `Link`; the new device lets in only a device that shows a device list while it is waiting.

Over that session, each message on its own unidirectional stream, postcard-encoded `LinkMessage`:

1. Keeper: `Token(derive(suite, "link keeper", [code secret, binding]))`, where the code secret is `derive_key("burrow link code", code)` and `binding` is the session's.
2. New device: checks it, answers `Token(derive(suite, "link device", ...))`. A wrong token, or none within 10 seconds, ends the session on either side. Once one keeper's token checks out, the new device lets no other keeper in; the offer also ends after ten minutes.
3. Both show four BIP 39 words from `derive(suite, "link words", [binding])`, 11 bits each. The person compares them.
4. New device, once the person has confirmed the words on it: `Confirmed`.
5. Keeper, once confirmed on its side too and after `Confirmed`: `Grant { list, finding, root, pages, digest }`: the next device list, which has the new device in it, the person's finding secret (`Keyed`), the 32-byte root only when the keeper role moves to the new device, and the number of snapshot pages and their digest. The keeper signs the next list from its newest one after the device confirmed and installs it. It then sends `Page { number, page }` for each page, numbered from 0: the person-wide state it shares with its own devices (the `Bonds` parts, then the friends' signed lists as `Bonded` entries, then the person's own earlier lists as `Lists`, oldest first: the unbroken chain the keeper retains that leads to the new list, at most 63), frozen when the grant was made. `digest` is BLAKE3 over each page's length (u64 big-endian) and encoding, in order. The new device checks the list names it with its own keys and is signed by the person it is talking to, that a root it was given belongs to that person, that every page came in order and the digest matches, and that the earlier lists, if any, chain to the new list; only then does it take the state, with the same merge as `Bonds` from a sibling, and keeps the earlier lists as its history, so it can answer a friend who asks for the lists after an old version (`ListsWanted`). There is no transfer id: a link that fails starts over with a new offer.
6. New device, once the app has saved the state (and the root, when it took the keeper role): `Live`. The keeper reports success only after `Live`, within five minutes, or ten when the keeper role moves; then the app deletes the root there. If the grant or a page cannot be sent, or `Live` does not come, the keeper signs another list without the device and reports the failure; when the keeper role was to move, it says this device keeps the root.

A keeper links one device at a time: while one link is open, another is refused. The slot is free again as soon as the keeper's confirm returns, whether it succeeded or not.

Moving the keeper role keeps the person's identity: the root travels inside the end to end encrypted session, the same root the recovery phrase holds. Moving the person to new identity keys is a separate act (a rollover, see People and devices), done on the keeper or from the phrase when a device holding the root may be in the wrong hands.

The grant names only the newest device list; a new device fills in older ones with `ListsWanted` like any device that is behind. A device that is waiting for the grant and pages has no person-wide state of its own, so it publishes nothing and sends no `Bonds`; once it has taken the snapshot, newer changes reach it through ordinary `Bonds` from any sibling.

Pending rollovers are part of what the person's devices share: each records which friends have followed it, and a device keeps only the chain that leads, link by link, to the person's identity now, at most four. A friend who has not followed gets the whole chain, oldest first, from whichever of the person's devices it meets, but only once it is a friend: a session let in on an invite alone gets none. The person's own devices follow a rollover of their own person the same way, and still let in a device of theirs that is a step behind or ahead in that chain.

## Messages between friends

One message per unidirectional stream, as one frame: `Envelope { id: u64, kind: u16, version: u16, body }`. `id` is random; a message sent again after a stalled connection keeps it, and a receiver drops an id it has heard among the last 1024. A kind or version a build does not know is skipped. Messages are at most 65 KiB.

| Kind | Message | Body (version 1) |
| --- | --- | --- |
| 1 | Request | version 3: name, the ticket from the invite, the sender's half as `Keyed`, at most its list (shown in the handshake). Ignored without a live ticket. The finding secret goes only after acceptance, in `Keys` |
| 2 | Accept | version 3: name, the sender's finding secret and its half, both `Keyed` |
| 13 | Keys | version 3: `(finding, half)`, both `Keyed`: the sender's person's finding secret and its half of the pair with the receiver. Sent at the start of a session, after either changes until sent once, and again after answering `ListsWanted`; a receiver takes each by the rule above. Until both halves are there, the two have no pair: letters and seed tags wait |
| 3 | Decline | empty |
| 4 | Remove | empty |
| 5 | Presence | `Offline`, `Online` or `Playing { title_id, game, room }` |
| 6 | Profile | name, avatar (`Animal { name }` or `Picture { hash }`) |
| 7 | PictureAsk | BLAKE3 hash |
| 8 | Picture | hash, bytes (at most 64 KiB) |
| 9 | Rollover | the rollover statement and the new device list. Sent to every friend, and again whenever a friend who has not had it is met, until each has. A friend who missed several gets them oldest first. A rollover counts as delivered to a friend only when they answer `Followed` |
| 10 | Item | a sealed item (see Items), from a friend's device or one of the person's own |
| 17 | Hold | a lookup tag, a sealed item, and the hashes and sealed sizes of its attachments: please keep this for the friend it is for. Taken only from friends |
| 18 | SeedWanted | lookup tags, at most 1024 per message |
| 19 | Seeded | items held under those tags, in messages of at most 48 KiB |
| 20 | Drop | (tag, item id) pairs the holder may let go of, from the friend who handed them |
| 22 | Took | ids of items the sending device's app has kept (now or before); only this counts as delivered. An item the app has not confirmed yet is taken again, and given to the app again, each time it is handed over. Holders are used only for devices the item could not be handed to |
| 23 | Bonds | the person-wide part of the circle with friendship summaries (see A person's own devices). Only between one person's devices |
| 24 | BondsWanted | person ids whose full entries the sender wants. Only between one person's devices |
| 25 | Bonded | `(summary, device list)` entries answering `BondsWanted`, in messages under a size budget. Only between one person's devices |
| 21 | Push | where to wake the sending device: up to four push targets (ntfy, Gotify, UnifiedPush, webhook), each a public https address. Sent to friends and to the person's own devices on meeting and when it changes; an empty list clears it |
| 16 | Followed | the person id the sender now follows the other side as, sent after taking a rollover (or on getting one already taken) |
| 11 | Lists | device lists of the sender's person, oldest first |
| 12 | ListsWanted | the version the asker knows; the answer is every later list, in `Lists` messages of at most half a message's budget each, oldest first. The asker gathers them over the session until the chain to the list it was shown is whole |

Request, Accept and Decline come from anyone; Accept and Decline count only after a request this side sent, and Request from someone whose device list checks out. Everything else is read only from friends, and only from devices on their list.

## Items

An item is something one person sends that only named devices can read: a direct message now, later attachments and posts. `Item { version: 2, suite, id, commit, wraps, body }`, postcard-encoded: An encoded item is at most 4096 bytes under the message budget, so it fits a `Hold` with its attachment hashes; a sender refuses to seal a bigger one (too many devices or too long).

- `id` is 16 random bytes.
- A fresh 32-byte content key is wrapped for every recipient device: `Wrap { ciphertext, key }`, where `ciphertext` is an X-Wing encapsulation to the device's KEM key and `key` is the content key sealed under `derive(suite, "item key", [shared, id, BLAKE3(ciphertext), recipient endpoint])`, counter 0, `id` as associated data. Wraps do not name their device; a device tries each. At most 64.
- `body` is `Signed { from, device, to, sent, kind, content, signature }` sealed under `derive(suite, "item body", [content key])`, counter 0, with `derive(suite, "item wraps", [id, commit, wraps])` as associated data. `commit = derive(suite, "item commit", [content key])`; a recipient checks it after unwrapping, so every recipient opens the same plaintext (ChaCha20-Poly1305 alone does not commit to its key). It is a plain hash of the key, not a transform over the AEAD's output. The signature is the sending device's, under `"burrow item"`, over `(id, wraps digest, from, device, to, sent, kind, content)`, so the audience cannot be changed after signing, and only a recipient learns or can check who sent it.

Items are taken only over sessions with a friend's device or one of the person's own. A recipient drops an id it has already taken before opening anything, checks the signature against the sender's device on the sender's list (a friend's, or its own person's), and takes an item only when it is to its person from a friend, or from its own person to a friend, and when `sent` is no more than 45 days old (30 days of waiting plus 14 of seeding plus a day) and no more than a day ahead. It remembers the ids it took, with their `sent`, for that window.

Kind 1 is a direct message: `content` is `Direct { text, reply_to: Option<id>, attachments }`, text at most 16 KiB, at most 16 attachments. It is sealed for the friend's devices and the sender's other devices, and handed to each over its session. A device answers `Took` with the ids it has taken, now or before, and only that marks an item delivered to that device; until then it is handed over again each time they meet. A device that cannot be reached gets it when it is next met; items wait at most 30 days and 256 per device, and those for a removed friend are dropped. The sender's other devices, which get their own copy, queue it for the friend's devices too, so whichever of them meets the friend first delivers it; the friend drops the copies by id. Attachments are fetched from the sender's devices, then from this person's own other devices, then from friends who have them.

## Seeding

A lookup tag is `derive(suite, "seed tag", [pair secret, day])`, with `day` the Unix time divided by 86400 when the item was sent. A sender that could not reach every device of the recipient sends `Hold` to at most three friends it has a live session with. A holder keeps the item, in its blob store rather than its circle, if its policy allows: at most 64 items and 4 MiB of items per friend, the attachments' sealed sizes within its cap per friend, and an expiry of at most 14 days. Over those limits the friend's oldest items go first, and when a holder keeps 4096 items in all, the friend holding the most loses its oldest. It fetches the attachments from the sender over a `Blobs` connection. When a device meets a friend, it sends `SeedWanted` with the tags of all its other friendships for the days since it last asked that friend (at most the last 14), and the friend answers `Seeded` with what it holds under them. The asker opens and checks each item as if it had come from the sender. When every device of the recipient has answered `Took` for an item, the sender owes each holder a `Drop`, sent the next time they meet.

## Attachments

A file is sealed under a fresh 32-byte key in 64 KiB chunks: chunk `i` is sealed with ChaCha20-Poly1305 under `derive(suite, "attachment chunk", [key])`, counter `i`, associated data one byte, 1 for the last chunk and 0 otherwise, so a file cut at a chunk boundary does not open. The sealed chunks, one after another, are one iroh-blobs blob. `Attachment { hash, key, size, name, mime }` (the blob's BLAKE3 hash) travels only inside an item.

To fetch, a device dials one of the sender's devices with the purpose `Blobs`. The listener lets in only its own person's devices and friends' current devices, and then hands the connection to the iroh-blobs provider (the blobs protocol on the same QUIC connection, after the handshake), which answers a request for a hash only when the asker may have it: its own person's devices may have anything; a friend may have an attachment it was sent, one it sent, or one this device holds for seeding, and then only a blob it fetched from the friend who handed it the item (not one it already had from elsewhere), and only to a friend who asks with a matching tag. Handing over an item grants its sender nothing. The holder also makes room for the item itself under its storage cap before keeping it. Requests for several hashes at once, observing and pushing are refused. The fetcher stops as soon as it has received more than the sealed size the attachment record implies, checks the blob against its hash as it streams, checks the complete blob's size, and keeps nothing from a fetch that fails.

## Rooms

A guest dials the host with the purpose `Room`; the node lets it in only while it hosts a room, and only when the guest's device list is one it has the whole chain to (a list ahead of the chain waits until the lists between are fetched). Over that session:

- The guest's first unidirectional stream carries `0 ‖ Hello { name, token }`, where `token = derive(suite, "room token", [room secret, binding])` and `binding = derive(suite, "binding", [handshake, transcript])` from the session. The host closes the connection with code 1 on a wrong token, on no hello within 30 seconds, or when every slot is taken, and with code 0 when the room closes; a guest does not dial again after either.
- The host answers, and repeats whenever the room changes, with `0 ‖ Roster { members, you, token, host }` on a unidirectional stream, `host` being the host's signed device list, which the guest checks names the device it reached and does not leave out of a newer list the guest holds for that person; where `token = derive(suite, "room host token", [room secret, binding])`; on every join and every reconnect the guest waits up to 30 seconds for the first roster, takes nothing else from the host (streams before it are dropped) and sends nothing but its `Hello` until the token checks out, and leaves a room whose host's token is wrong or missing. Slots are the host's 0, guests from 1; a guest who comes back gets its slot back.
- Datagrams are `slot (u16, big-endian) ‖ data`: to the host, the slot it is for (65535 is everyone); from the host, the slot it came from. One too big for the path goes on a unidirectional stream as `1 ‖ slot ‖ data`.
- A stream to a member is a bidirectional stream whose first frame is `Open { to }` from a guest or `Opened { from }` from the host. The host passes a guest's stream on to its target frame by frame.

A passphrase room's secret is `derive_key("burrow room secret", stretched)`, where `stretched` is Argon2id (64 MiB, 3 passes, one lane) of the passphrase, whitespace collapsed and lower-cased, salted with `derive_key("burrow room salt", topic)`.

## Records on the Mainline DHT

Every record is a BEP 44 mutable item. Its Ed25519 signing key, and a 32-byte sealing key, come from `derive_key("burrow <kind> signer" / "burrow <kind> seal", material)`, so only someone who knows the material can find, read or write it. The value is `nonce (24 bytes) ‖ XChaCha20-Poly1305(sealing key, format (u8, now 1) ‖ length (u16) ‖ value ‖ zeros, the item's public key as associated data)`, padded so every record is the same size. `seq` is the writer's clock in whole seconds times a million plus a random offset, always above the writer's previous one, and readers ignore items more than a day ahead. Records are read as a DHT client and republished every 36 to 54 minutes, since DHT nodes drop them after about two hours.

| Kind | Material | Value |
| --- | --- | --- |
| `address` | finding secret or a live ticket ‖ day (u64, days since 1970) ‖ endpoint id | the device's `EndpointAddr` (relay URL and direct addresses, dropping addresses until it fits) |
| `letter` | pair secret ‖ day ‖ sending device's endpoint id | the sender's last three unread letters to that friend, each `Letter { number, sent, body }`, bodies at most 240 bytes |
| `room` | Argon2id of the passphrase (see Rooms) | `RoomRecord { version: 1, host: EndpointAddr, opened, signature: Option<bytes> }`, ignored after a day. Readers take the host from any version; `signature` is empty for now and kept for a host's signature later |

Readers look under today's key and yesterday's. A device publishes its address under its person's finding secret and live tickets whenever its addresses or those secrets change (a new invite is findable at once), and again every 36 to 54 minutes. Every dial to a known device, one's own or a friend's, for any purpose, that fails looks the device up under its person's finding secret and tries once more. Letters go straight to a friend who is connected (`Letters`, kind 14); otherwise the sender publishes them and republishes them with the other records until the friend acknowledges them (`LettersRead`, kind 15, version 2: `(device, up_to)`, the sending device and the highest number read from it, sent to that device; another device of the same person ignores it), whether it read them from the DHT or was handed them when the two met. Each sending device numbers its own letters and publishes them under its own key; readers read every device on the friend's list and remember the numbers they have seen per device, so a letter is shown once.
