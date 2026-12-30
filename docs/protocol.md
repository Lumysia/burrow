# Protocol

Wire facts another implementation needs. Everything not listed here is not on the wire yet.

## Encoding

Shapes are in [wire.cddl](wire.cddl) (CDDL, RFC 8610), with a fixture per rule that CI checks against both the schema and the code.

CBOR (RFC 8949), deterministic form: definite lengths, shortest integers, map keys sorted by encoded bytes. Only string-keyed dictionaries are maps; a dictionary with any other key type is an array `[k1, v1, k2, v2, …]` and a set an array, both sorted by the encoded key or element. Integers fit in 64 signed bits: 2^63 and above, or below −2^63, is malformed in any field. A decoder checks the size limit first, reads one item at most 64 deep holding at most 262,144 items (a `chunk-list` 8 and one for every 8 bytes), and rejects duplicates, unsorted entries, trailing bytes, any other encoding, and integers outside the field's range. Unknown map keys are ignored.

## Identifiers

32 bytes. Text form: Crockford base32 (`0123456789abcdefghjkmnpqrstvwxyz`), lowercase, no padding, 52 characters; input accepts upper case and reads `o` as `0`, `i` and `l` as `1`. A friend code is the first 16 characters (80 bits) of the person id, upper case, grouped `XXXX-XXXX-XXXX-XXXX`; its short code is the first two groups.

## Suite 1

Every purpose label is listed in `Sources/BurrowCore/Suite/Purposes.swift`. `frame(purpose, parts…)` = `"burrow"` ‖ suite as big-endian u16 ‖ for the purpose label and then each part: its length as big-endian u64 ‖ its bytes.

| Operation | Construction |
|---|---|
| Digest | SHA-256(frame(purpose, parts…)) |
| Derive | HKDF-SHA256, input key material = secret, salt = `"burrow suite 1"`, info = frame(purpose, parts…), 32 bytes unless stated |
| Signing key from a 32-byte seed | ML-DSA-65 seed = Derive(`"ml-dsa-65 seed"`, seed); Ed25519 private key = Derive(`"ed25519 seed"`, seed) |
| Signature | both sign frame(`"hybrid signature"`, purpose label, message); ML-DSA without a context string |
| Verifying key id | Digest(`"verifying key id"`, ML-DSA public key, Ed25519 public key) |
| Sealing key from a 32-byte seed | X-Wing private key (draft-connolly-cfrg-xwing-kem) with seed Derive(`"x-wing seed"`, seed) |
| Sealing key id | Digest(`"sealing key id"`, X-Wing public key) |
| Seal | HPKE base mode, KEM X-Wing (0x647a), HKDF-SHA256, AES-256-GCM; info = frame(`"sealing"`, purpose label); additional data as given |
| Envelope key from a 32-byte seed | ChaCha20-Poly1305 key Derive(`"envelope key"`, seed); its id is Digest(`"envelope key id"`, seed), and the seed is what gets sealed to readers |
| Envelope | ChaCha20-Poly1305, random 12-byte nonce; bytes are nonce ‖ ciphertext ‖ tag |
| Recovery phrase | BIP 39, English list, of the 32-byte root (24 words) |
| Comparison words | the first 11-bit groups of Digest(`"comparison words"`, transcript), as BIP 39 English words |

`Tests/BurrowCoreTests/Vectors/suite-1.json` holds a seed, the values derived from it, and a signature, sealed box and envelope that must keep verifying and opening.

## Sync

Shapes: `entry-body`, `signed-entry`, `sync-frame`, `parcel` and their parts in [wire.cddl](wire.cddl).

| Fact | Value |
|---|---|
| Entry signature | hybrid signature of the `entry-body` bytes, purpose `"log entry"`; the body travels as those exact bytes |
| Entry id | Digest(`"log entry id"`, body bytes); `previous` is the id of the author's entry before it in that scope (absent for sequence 1) |
| Entry size | `signed-entry` at most 256 KiB, its body at most 248 KiB; sequences start at 1 and stay below 2^63 |
| Fork | two different bodies for one scope, author and sequence, or a `previous` that doesn't match: the log stops there. Below an anchor (Log ends) two unread bodies are no fork: the one that chains to it counts |
| Pair scope | `log-scope` `pair` holds the two person ids in byte order |
| Record copies | a record kind for `ownAndFriends` is copied into every pair scope, one for `ownFriendsAndGroups` also into the `roster` scope of every group the writer is in; `burrow.profile` and `burrow.receiving-key` are of the second sort |
| Record change | its dot is `origin.dot` when present (a copy in a pair scope), else (author, sequence) of its entry, and its time likewise; `set.replaces` and `remove.observed` never name a device known to be another person's, and neither does an origin. In the own scope a change has no origin. A per-device record is its author's own: its origin names the author. What another device of the same person said about itself is passed on as `copy`, that device's own signed entry from the own scope; a reader checks its signature and gives the record the entry's dot and time |
| Channel | named `sync`, opened once by the lower device id on a link and kept for the link's life, also between devices that share no scope; one `sync-frame` per channel message, at most 576 KiB |
| Exchange | each side sends `holdings` for every scope it shares with the other, and a device of the same person also sends `list` frames, each a signed device list of a friend or group member it holds; each pushes `entries` the other lacks, in sequence order, and answers received entries with fresh `holdings`. A `holdings` report never lowers what the sender believes the other holds; a `want`, sent once after a membership change, sets it exactly, so entries refused under an older end are sent again, and is answered with `holdings` for that scope. A holding whose author never was a device of the scope is ignored, so a scope's report always fits one frame |
| Prune note | `pruned` lists sequence ranges below its own; holders delete those entries and count the ranges as held. `before` has, for each range that starts above 1, the id of the entry before it, so the chain can be followed across; notes from before it existed lack it |
| Sender key statement | `senderKey` with the envelope key id (`"envelope key id"` digest of the seed) and the reader devices; the seed is sealed with purpose `"sender key"` to the recipient's sealing key, additional data the CBOR array `[statement entry id, recipient sealing key id]` |
| Envelope | ChaCha20-Poly1305 of a `parcel-item` under the sender key; additional data Digest(`"entry envelope"`, CBOR of the key id) bytes. A `holdings` item is the parcel sender's report for the key's scope; an `entry` must belong to that scope |
| Sealed parcel | what a carrier moves: the CBOR `signed-parcel` sealed with purpose `"parcel"` to the recipient device's sealing key, no additional data, with that key's id beside it. Its body is the CBOR `parcel`, signed by the device in `sender` with purpose `"signed parcel"`; it names the key it was sealed to again, so a recipient can't pass it on as if sent to someone else. The receiver takes only sender keys the sender wrote, for scopes the sender is an active device in. A parcel holds at most 2 MiB of items |

## Carriers

Shapes: `keep-frame`, `held-mark`, `mail-address`, `push-targets`, `bell-letter`, `log-key`, `note`, `note-sheet` in [wire.cddl](wire.cddl).

| Fact | Value |
|---|---|
| Keeping | a device hands a `sealed-parcel` for a device of another person (or its own person) to at most three linked friends of different people, never the recipient's person, on channel `keep`: `hold`, answered `held` with the expiry in Unix milliseconds or `refused`. A keeper takes only from friends and keeps at most 256 MiB per friend for 7 days (at most 14), dropping that friend's oldest first |
| Asking | on every link to a friend, a device sends `ask` with its public receiving keys (at most 64); the keeper answers `prove`, for each key in order 32 random bytes sealed to it with purpose `"kept parcels"`, additional data the CBOR array `[keeper device id, asking device id]`, and the asker returns the opened bytes in `proof`, empty where it can't open one. For the keys proven, the keeper answers one `kept` per parcel sealed to one of them, then `end`; the asker answers `took` with the ids it stored or can never open, stopping at the first its store refused, the keeper deletes them and answers `end`. The side that opened a `keep` channel closes it |
| Mail address | per-device record `burrow.mail-address` (own, friends and groups): the device's own mail address and a random 32-byte key; an empty value means the device takes no mail |
| Mailing | one `sealed-parcel` per mail, sent from the sender's own address to the recipient device's address under that device's key ([Mail](#mail)). The recipient opens what it can, then deletes what it stored, what it can never open and every mail too large to fetch; what its store refused (a full disk) stays on the server |
| Doorbell | per-device record `burrow.push-target` (own and friends): the ways to ring the device, best first, each a `way` and what that way needs; empty means none. `post` holds a `url`, an https URL the device chose, such as an ntfy topic; it gets a POST of the fixed text `Something new`. `web` holds a Web Push subscription: the `url` and the public `key` and `secret` of the browser that made it, the private P-256 key `signer` it was made for, and the two notices to send, `waiting` and `call` (at most 1024 bytes each, whatever that browser shows). The notice is sealed to that browser (RFC 8291) and signed for the push service with `signer` (RFC 8292), kept there for a day, or a minute for a call, and replaces an undelivered one of its sort. `relay` holds a `url` and an opaque `handle` that the relay behind that url reads; it gets a POST of the JSON `{"handle": base64, "bell": base64}` with a [bell](#carriers) in it. A way the sender doesn't know is skipped, whatever else it holds. Only a current friend's record counts, never one from a group. When a keeper or a mail server takes something for a device, the sender rings the first of at most three (`relay` ways before others) that answers with a 2xx status, at most once per device in ten minutes. When none did, it tries again after a minute at the earliest, twice as long after each further failure and at most ten minutes. A `relay` or `web` way that answers 410 is not tried again until the record holds another in its place, and doesn't count as a failure. A call rings at once, without a carrier and within those ten minutes, and starts them anew. Only to https on public addresses, no redirects, no cookies, nothing read past the status, 10 s limit |
| Own doorbell | per-device record `burrow.own-push-target` (own): the same shape, for the person's other devices alone; `relay` isn't used there. A device fills this one or `burrow.push-target` and leaves the other empty |
| Bell key | message `burrow.bell-key` (v1) in a pair scope: 32 bytes, Derive(`"bell key"`, a random 32-byte secret of the writing device, the other person's id). A device writes it while its own `burrow.push-target` has a `relay` way and the newest one it wrote there is another; its secret is renewed after 30 days and it still opens bells under the two before. The newest one per writing device counts |
| Bell | the CBOR `bell-letter` of one `burrow.chat` message as it stands now, padded like an address record to 2852 bytes and sealed with ChaCha20-Poly1305 under the envelope key of Derive(`"bell"`, the rung device's newest bell key for the sender), no additional data, so always 2880 bytes. `group` is absent for the pair scope, `attachments` are media types. `isCut` says that the text ends early, or that an app payload was too large and `content` is absent. The key says who wrote it; `author`, `group` and `time` are what that person claims |
| Ringing with bells | the device that wrote a message sends one bell for it to every device of a friend that may read it and doesn't report holding it 5 s after this message was written, however many came before it, or 1 s when the app is being left, whether or not a carrier took it; a message with an edit only if the device may read both entries; once per device and message, never after a day, at most the 8 newest at once, for a call the newest first. The ten minutes don't apply, the pauses after a failure do. A ring for what a carrier holds waits for that message's 5 s too, and goes on to the next way when there is no bell key or no `relay` way took the bell. With a bell key and a `relay` way but no message to ring for, nothing rings on any way: what the carrier holds was rung for already or is nothing to read, such as read marks |
| Held marks | own record `burrow.held` (maximum): key the CBOR `held-mark` (pair or group scope, the marking person's author device, 0 own device / 1 mutual friend / 2 mail), value the highest sequence of that author a carrier took in that scope |
| Note key | message `burrow.note-key` (v1, 30 days) in a pair scope: 32 random bytes, written by each device when it has none younger than 7 days there |
| Notes | for day d (as in [Friends](#friends)) a device puts a `note-sheet` under the slot Derive(`"note slot"`, its newest note key, d), sealed and padded like an address record, `seq` its time in ms raised by one if needed so it only grows; again under its previous key while a device of the other person reports holding less than the newest key's entry; republished every 45 minutes while it has something. `notes` are the `burrow.chat` messages of its person in that scope that the other person's devices don't hold and that aren't noted, as they stand now: a plain text without attachments (after its latest edit) carries that text, a retracted one carries no `payload`, and one whose current state is anything else isn't a note; at most 7 days old, oldest first, as many as fit; a `note`'s time is the entry's hybrid time with device `dot.device`. `acks` are, per author device of the other person, the highest note this device took from their sheets and doesn't hold yet, with every earlier note of theirs on those sheets stored. Readers try the newest note key of each of the other person's devices for d and d − 1, take notes from that person's devices only and acks for their own person's devices only; when sheets disagree about one note, a note without `payload` wins, then the sheet with the higher `seq`; a note without `payload` removes a copy taken from an earlier note, one with a different text replaces it |
| Noted | own record `burrow.noted` (maximum): key a `log-key`, value the highest sequence of that author device the other person acknowledged by note, raised only through that author's undelivered chat messages that could go on a sheet; such messages count as received |

## People

Shapes: `listed-device`, `device-listing`, `signed-device-list`, `device-label`, `receiving-key`, `device-end`, `device-held`, `link-offer`, `link-frame`, `device-request-note`, `handover-note`, `root-change`, `signed-root-change` in [wire.cddl](wire.cddl).

| Fact | Value |
|---|---|
| Root key | the 32-byte root (the recovery phrase) is the seed of a hybrid signing key |
| Person id | Digest(`"person id"`, root ML-DSA public key, root Ed25519 public key) bytes |
| Device id | Digest(`"device id"`, person id, device ML-DSA public key, device Ed25519 public key) bytes |
| Device list | a `device-listing` signed by the root key with purpose `"device list"`; the `signed-device-list` carries the body bytes, the root's verifying key and the signature. Its id is Digest(`"device list id"`, body bytes) |
| Well formed | 1 to 12 devices with distinct ids, each id derived from the person and its key, the keeper among them, `person` equal to the root key's person id, `version` 1 exactly when there is no `previous`, `issued` not before `chain` |
| Chain | `chain` is the time (ms) its version 1 was issued; each later version names the id of the one before as `previous`. A fresh start after losing every device is a new chain |
| Accepting a list | a higher version of the current chain, or a new chain started after the current list was issued; versions in between aren't needed |
| Conflict | two lists for one chain and version, a list whose `previous` differs from the version before it that was seen, or a new chain started no later than the current list, or a list of an older chain issued after the current chain started. The person is held at the current list until the conflict is settled |
| Kinds | `burrow.device-label` (record, latest per key, own; key the device id bytes, value `device-label`), `burrow.receiving-key` (record, per device, own, friends and groups; value `receiving-key`), `burrow.device-list` (message v1, a `signed-device-list`), `burrow.device-end` and `burrow.device-held` (message v1, a `device-end` and a `device-held`), kept forever; `burrow.device-request` (message v1, a `device-request-note`, 7 days) and `burrow.keeper-handover` (message v1, a `handover-note`, 30 days), own scope only |
| Receiving key | renewed every 7 days; sealed to only while under 8 weeks old |
| Removal | the keeper appends the new list, then a `burrow.device-end` per removed device to every scope it is in, with the number and digest of the last entry it holds there (`end`, absent if it holds none). A device that holds more of the removed one in a scope appends `burrow.device-held` with the last entry it holds, whole. The keeper checks that the removed device signed it for this scope and that its number is higher, then appends a `burrow.device-end` at that entry. A device's end in a scope is the highest valid `burrow.device-end`: entries above what a reader held when it learned of the removal are taken only when they lead, digest by digest, to the entry it names |
| Valid end note | its entry's `basis` is the id of a list of the device's person that names the entry's author as keeper and doesn't list the device |
| Link code | a `link-offer`: the new device's temporary peer, the id of its verifying key, a 16-byte secret and the temporary endpoint's address, which the scanning device dials |
| Linking | on channel `burrow.link`, one `link-frame` per message. The scanning device picks 32 random bytes and sends `hello` with proof Digest(`"link code"`, `"proof"`, secret, list id), commitment Digest(`"link code"`, `"commitment"`, secret, those bytes), its list and, optionally, its own address. The new device sends 32 random bytes of its own (`answer`), and only then does the scanning device show the bytes it committed to (`reveal`); if they don't fit the commitment the new device closes the channel. Both then show the first four comparison words of Digest(`"link code"`, `"words"`, the CBOR `link-offer`, list id, the scanning device's bytes, the new device's bytes). The new device answers `join` with its name and key (whose id must match the code); the scanning device sends `waiting` while the keeper decides, then `done` with a list naming the new device, or `refused` |
| Leaving | a device that signs out writes a `device-left` note (message kind `burrow.device-request`) in its own scope; the keeper removes the entry's author from the list when it is a listed device other than the keeper |
| Handover | the root seed sealed with purpose `"keeper handover"` to the new keeper's receiving key, additional data the CBOR array `[list id, recipient key id]`; the new keeper answers `received` with that list id, and the old one deletes its root only for the offer it has pending to the current list's keeper |
| Root change | `root-change` (old and new root verifying keys, time) signed by both roots with purpose `"root change"`, carried with the new person's first list as `signed-root-change` in message kind `burrow.root-change` (kept forever) in every scope of the person |
| Safety code | the first eight comparison words of the two person ids concatenated in byte order |

## Friends

| Fact | Value |
|---|---|
| Kinds | all records of the person's own scope: `burrow.friend-mine` and `burrow.friend-theirs` (maximum; key the person id bytes, value a `say`: my latest say toward that person and theirs toward me), `burrow.friend-told` (maximum; key the person id bytes, value my latest `say` that person confirmed), `burrow.friend-ask` (latest per key; key the person id bytes and the big-endian u64 sequence number, value `friend-ask`: the request this side sent with that say), `burrow.friend-route` (add-remove set of `friend-route`: a reply secret or a device, with its last address, of that person), `burrow.friend-profile` (latest per key; person id bytes to the `profile` they introduced themselves with), `burrow.blocked` and `burrow.muted` (add-remove sets of person id bytes), `burrow.nickname` (latest per key; person id bytes to UTF-8), `burrow.friend-settings` (latest per key; `findable-by-code` to a CBOR bool, `code-salt` to 16 bytes), `burrow.invite` (latest per key; invite id to `invite-terms`), `burrow.invite-use` (grow-only set of `invite-use`), `burrow.invite-revoked` (grow-only set of invite ids) |
| Friend | stage 3 and not blocked; each friend adds the pair scope of the two person ids |
| Friend code | the first 80 bits of Digest(`"friend code"`, person id, code salt) in Crockford base32, 16 characters; a reset writes a new salt |
| Invite link | `burrow:invite/` followed by the Crockford base32 of an `invite-link` |
| Channel | `friends`, opened by either side of a link; the opener sends one `friend-frame` (at most 112 KiB, so a moved root with a full list of devices fits) and reads one answer, waiting at most 10 s |
| Introduction | `hello` with the way (an invite ticket or the code salt); the answer is `introduce` with the profile when the way admits, else `unknown` |
| Admitting | an invite ticket whose id is known, secret equal, not revoked or expired, used by fewer other people than `uses`; a code salt equal to the current one while findable. At most 10 new requests per 10 minutes per device |
| Says | a `say` is `seq << 32 \| word << 30 \| saw`: `seq` (1 to 2^30 − 1) counts the sayer's says toward that person, word 1 ask, 2 accept, 3 no, `saw` the other side's `seq` seen when saying it. Stage from my latest say m and theirs t: t no ends unless m is an ask t didn't see (`t.saw < m.seq`, still sent); m no ends unless t is an ask m didn't see (received); otherwise ask alone is sent or received, an accept with nothing on the other side is nothing yet, two asks or two accepts are friends, an accept of an older say than the other side's latest ask leaves that ask pending |
| Finding secret | `burrow.finding` (latest per key, own and friends; key empty, value 32 random bytes), written anew where a friendship ends and when a device leaves the list |
| Slots | for day d (UTC milliseconds / 86 400 000, big-endian u64): own address Derive(`"finding slot"`, finding secret, device id, d); until a request is answered the asker's Derive(`"reply slot"`, reply secret, device id, d); an invite's door Derive(`"door slot"`, ticket secret, ticket id, d); the friend code card Derive(`"code slot"`, UTF-8 code text, d). Each is a board slot; readers try d and d − 1 |
| Address record | an `address-card` (the code card carries `salt`), prefixed by its big-endian u16 length and zero-padded to 932 bytes, sealed as an Envelope under the key seed Derive(`"board record"`, slot) with additional data its locator Digest(`"board locator"`, slot); `seq` is the publisher's time in ms; a reader drops a card whose `seq` is more than a day ahead of its clock or whose device isn't the one it looks for, and tries every other. Published on start, on every address change and change of what it publishes, and every 45 minutes |
| Pointers | on a link with one of its own devices or a friend's, a device sends `pointers`: up to 24 sealed own address records it published or opened, at most two days old. Receivers keep those whose locator they can compute for their own or their friends' devices |
| Recovery | `burrow.recovery` (latest per key, own and friends; key empty, value Derive(`"recovery secret"`, root seed)), written by the keeper. The keeper publishes its address record under Derive(`"recovery slot"`, recovery secret, d). A restore request's way is `restore` with Digest(`"restore proof"`, recovery secret, asker's person id) |
| Group secret | one counts when its author is a member at its basis and every counting `remove` and `leave` is its basis or an ancestor of it; the latest by (hybrid time, author device, sequence) is current. When the current one's basis lacks a create, add, remove or leave, member devices write a new one: the author of the latest such change at once, every other member device after 5 s × (1 + its place among the group's active devices by id) unless one arrived |
| Group addresses | a member device publishes its `address-card` (as in Friends) under Derive(`"group slot"`, current secret, device id, d) for each group it is in, and looks a member up under the two latest secrets that count. When a secret stops being current it puts a record sealed under a random slot at its own slots of that secret for d and d − 1, with a higher `seq` |
| Moves | after a confirmed root change from A to B, a friend joins A's friend records into B's with nickname, mute and block, then ends A with a no of its own that is never told. A moved person's devices join their friend records from A's own scope on every start (a pending request's `burrow.friend-told` left behind, so it is told again) and copy `burrow.profile` and the other friend kinds once, marking `moved-from` in `burrow.friend-settings` |
| LAN | Bonjour service `_burrow._udp`; instance name the Crockford base32 of the locator of the device's finding slot for the day; TXT entries `0`, `1`, … holding the sealed address record in 200-byte pieces; a device with no address announces a record with neither relays nor direct addresses. The service's own UDP port takes QUIC packets for the device's endpoint, each remote port one flow |
| Telling | a device tells a person while its `burrow.friend-told` is below `burrow.friend-mine` (an ask only once its `friend-ask` is there), first to the devices in their routes, then to their listed devices, with `say` holding its latest say, `seen` its latest of theirs, the request while the latest is an ask (or a restore request while friends), and `moved` its signed root change after a root replacement. The receiver records a moved sender's root change, takes the say into the old person's bond if it has none for the new one, and answers `say` with its own, `answer` true; it answers `notYet` instead, keeping nothing, when it has no bond and is over the request rate, or when the say would show a request whose way it doesn't admit. An answer's `seen` raises `burrow.friend-told` up to the sender's latest. Lookups try their finding slot (while friends or owed), their reply slots, and the door or code card of the way in this side's requests. Requests, routes and profile go once the latest say is confirmed and it is ended, or friend with their finding record and profile in the pair scope; until then this side publishes under every reply secret of its requests |

## Chats

Shapes: `chat-message`, `chat-change`, `receipt`, `chat-cutoff`, `message-mark`, `log-key`, `attachment`, `attachment-original`, `chat-content` in [wire.cddl](wire.cddl).

| Fact | Value |
|---|---|
| Kinds | messages in the conversation's scope: `burrow.chat` (v1, a `chat-message`, kept forever), `burrow.chat-change` (v1, a `chat-change`, forever), `burrow.receipt` (v2, a `receipt`: `through` for each author device the position read through, `beyond` single messages read above it, 30 days). Records of the person's own scope: `burrow.read` (maximum; key a `log-key`), `burrow.read-beyond` and `burrow.deleted-message` (grow-only sets of `message-mark`), `burrow.chat-cleared` and `burrow.chat-hidden` (latest per key; key the `log-scope`, value a `chat-cutoff`: `through` for each author device the highest message sequence the device held, `notes` messages above that it held as notes; a message is cut when its position is covered, so one it hadn't seen or written later never is; a new mark is merged with the one before). A record for friends and groups: `burrow.receipt-sharing` (latest per key; `read-receipts` to a CBOR bool, true when absent): whether the person sends receipts, so others don't wait for theirs |
| References | a reply or change names its target by author device and sequence in the same scope |
| Changes | count only when the change's author is the same person as the target's; any unsend hides the message; otherwise the edit with the highest (time, author device, sequence) shows |
| Text | at most 16 KiB of UTF-8; a `burrow.chat` payload at most 120 KiB |
| Originals | an `attachment` may carry `original`: the file as picked, with its name and media type, when `file` is a smaller copy for showing. Both files are offered in the scope the entry arrives in |

## Presence and statuses

| Fact | Value |
|---|---|
| Channel | `status`, opened by each side of a link toward its own devices and friends (toward friends only while not hidden); one `status-item` per message, at most 96 KiB. The opener sends every live item that device may read, then each change |
| Item | `kind` and `key` name the slot; no `value` clears it; `ttl` is milliseconds until it expires, at most a day. Every item from a device goes when its channel closes |
| Readers | a kind with readers `own` goes to own devices only, `ownAndFriends` also to friends; a status kind can't have `ownFriendsAndGroups` |
| Presence | kind `burrow.presence` (status, own and friends, 90 s, sent again every 45 s), key empty, value `presence-status`: the app's activity bytes and the ticket of an all-friends room |
| Kinds | `burrow.presence-settings` (record, latest per key, own; `hidden` to a CBOR bool), `burrow.last-seen` (record, per device, own; an array of `seen-device`: when this device last saw each own or friend device, and itself at the time of writing, ms) |

## Groups

Shapes: `group-seat`, `log-end`, `group-operation`, `group-change`, `group-invite`; `log-scope` `roster` in [wire.cddl](wire.cddl).

| Fact | Value |
|---|---|
| Group id | Digest(`"group id"`, creator person id, creator device id, CBOR of the `create` operation); the `create` is the first entry of that device's roster log |
| Change id | Digest(`"group change"`, CBOR `dot` of its entry, CBOR `{ "step": { "operation": { "_0": group-operation } }, "parents": [* digest] }`); for a move the step is `{ "move": { "to": identifier, "list": signed-device-list } }`. Two versions of a forked entry are two changes, each judged like any other |
| Fork repair | with the holdings of a roster each side sends `heads`, its counting changes nobody builds on, when they differ from the last it sent there. Who lacks one of those, or a parent of a change it holds, while its logs reach as far as the sender's (a forked log counts as reaching), asks for up to 32 by id with `wantStrays`; `strays` answers with the signed entries. An entry taken this way counts once its signature and id check out; it is kept beside the logs and passed on by id only |
| Kinds | `burrow.group-change` (v2, in the `roster` scope; a v1 `create` marks a group from before these rules, which is shown as outdated and not used), `burrow.group-invite` (v1, in the own or pair scope; `creator` is the current list of the person who wrote the `create`, left out when that is the inviter; until the create arrives the invitee counts the inviter and the creator as the roster's writers), `burrow.group-muted` (add-remove set of group ids, own), `burrow.group-secret` (v1, in the `group` scope, the payload is 32 random bytes) |
| Roles | 0 reader, 1 member (posts), 2 inviter (adds readers and members), 3 admin (everything below, within Seniority); anyone may `leave`, which nobody else can write for them; at most 64 members: an `add` that would seat a 65th in Order is void for good, so of concurrent adds at the cap the later loses; a `create` carries as many seats as fit one entry and the creator adds the rest right after it, each `add` naming the one before |
| Grants | a `create` seat and an `add` each give a grant and open a membership; a `role` ends every grant its author saw the person hold and gives one that continues the same memberships; a `remove` or `leave` ends every membership its author saw. A person is seated while a counting grant of an open membership is left; with several (concurrent `role` changes) the highest role holds, then the earliest in Order |
| Seniority | an admin removes or changes the role of people below admin and of admins whose admin grant comes later in Order, never of an earlier one; the creator's is the first. An admin may lower their own role |
| Order | a change's depth is one more than its deepest parent; Order is by depth, then id bytes |
| Validity | a change is checked against the group as of its own parents; one that fails there is void everywhere |
| Counting | of the valid changes, first every `leave` counts, then moves in Order, then the rest by their author's grant: admins before others, then by the grant's place in Order, an author lowering their own role first, then Order. In that sequence a change counts unless the grant or move it rests on doesn't, or a counting change it isn't an ancestor of has ended its author's memberships, that grant or, by a move, the identity; a `remove` or `role` on someone else also fails when a counting change its author didn't see made the target a senior admin. So what an admin wrote after being demoted or removed is void however old the parents it names |
| Windows | a person reads author A's content entries s with from[A] < s ≤ through[A] for each membership: from an add's (or the create's, all zero) positions to the positions of what ended it; a missing author counts as 0. A membership ended by a `leave` also doesn't cover an entry whose basis is that `leave` or a descendant |
| Basis | content and roster entries carry the id of the writer's head; a writer with several heads first appends `merge` |
| Posting | content in a group waits until its basis is known. A message, edit, moment or moment change counts when it names a basis at which a counting grant makes its author a member or above, and, for every counting `remove`, `leave` or `role` to reader of the author that its basis doesn't include, its sequence is within the `positions` (or the `ends`) of that change; a limit on a person covers every identity their seat has had |
| Log ends | `positions` name each author's last entry the writer held in a row, with its id in `head`. That entry, or the one a `leave` names in `ends`, is the anchor of a person's log: for someone who is out the log ends there, for a reader or someone who is back it goes on above. An entry up to the anchor that a device hasn't read yet counts only once the entries from it to the anchor chain, so nobody can sign another under an old number. A pruned range is crossed with the note's `before`; without it, what lies behind counts as missing, or, for someone who may post again, is taken unchecked. A change without `head` admits nothing a device doesn't hold already |
| Roster authors | everyone a valid change ever seated keeps writing the roster, so every device can check the same changes; someone who is out reads each author's entries up to the newest change that what ended the membership had seen, itself included, and follows the roster again once an invite is newer than what ended their membership |
| Moves | a `burrow.root-change` in the `roster` scope whose old person is its author is a change with parents `[basis]`: the new person takes the old one's role and windows; a later `remove`, `leave` or `role` limits both; it needs the author to be a member and the new person not to be; of several moves by one person the first in Order counts |

## Moments

Shapes: `moment-post`, `moment-action`, `moment-change`, `moment-copy`, `moment-author-note` in [wire.cddl](wire.cddl).

| Fact | Value |
|---|---|
| Kinds | messages, 30 days: `burrow.moment` (v1, a `moment-post`), `burrow.moment-change` (v1, a `moment-change`), `burrow.moment-copy` (v1, a `moment-copy`), `burrow.moment-author-note` (v1, a `moment-author-note`) |
| Ids | a moment is Digest(`"moment id"`, author person id, salt); a comment Digest(`"moment comment"`, moment id, commenter person id, salt) |
| Audience | to friends: the post in the pair scope with each one, or in the author's own scope when there is nobody; to a group: the post in its content log |
| Author's note | a `moment-author-note` in the author's own scope, counted nowhere else; the post then says `hasAuthorNote`, in every scope it is in, so a device of the author that has the post and not the note knows it lacks one |
| Shared later | the same `moment-post` (so the same id) in the pair scope with the added friend, with `postedAt`, the milliseconds it was first posted; before it, the author's own comments, comment deletions and like, each with `madeAt`. A post or change is dated by the earlier of that field and its entry's time. The author's devices copy the others' comments and likes as for any audience scope |
| Changes | written into every scope of the moment the writer is in; a delete counts only from the author, comments and likes are ordered by (hybrid time, author device, sequence) of the entry that wrote them, a like being the latest per person; in a group, posts and changes count as Posting under Groups says |
| Comments | text, optionally up to 4 `attachment`s (`Limits.commentAttachments`) and the id of the comment of the same moment it answers; `burrow.moment-change` is at most 48 KiB. An attachment's file is offered in the scope the comment arrives in, like a post's |
| Copies | the author's device copies every comment or like it gets in one audience pair scope into each other one, as the commenter's `signed-entry` with their `signed-device-list`. A copy counts when its writer is the moment's author, the list verifies, the entry is in the pair scope of the writer and the list's person and is signed by a device on the list. A reader who holds a list of that person takes the copy's list in its place only when it is newer and no fork; otherwise the device must be on the list held too. What counted when it arrived stays, and a reader keeps the newest list a copy brings |

## Files

Shapes: `chunk-info`, `chunk-list`, `file-frame` in [wire.cddl](wire.cddl).

| Fact | Value |
|---|---|
| Chunks | FastCDC with gear table g[i] = the first 8 bytes (big-endian) of Digest(`"chunk gear"`, the byte i); hash ← (hash << 1) + g[byte], starting at the minimum; cut where hash & 0xFFFF800000000000 = 0 before 64 KiB, hash & 0xFFFE000000000000 = 0 after, or at 256 KiB; nothing shorter than 16 KiB except the last chunk |
| Ids | a chunk is SHA-256 of its bytes; a `chunk-list` level 0 lists the file's chunks in order; while its encoding is over 256 KiB it is chunked the same way and listed at the next level; the file id is SHA-256 of the top list's encoding, which travels as a chunk of its own |
| Limits | a file has at most 2^20 chunks, about 80 GB, so its top list is level 0 or 1. A reader refuses any other level, a chunk of 0 or more than 256 KiB, an id that isn't 32 bytes, and, before it asks for them, list chunks that add up to more than 32 + 50 × (declared file size / 16 KiB + 1) bytes |
| Channel | `files`; the asker sends `want` with the file id and at most 8 chunk or list ids, the holder answers each with `chunk` or names it in `missing` |
| Have | a holder that answered `missing` for a file it didn't hold whole or wasn't allowed to serve sends `have` with the file id on a new `files` channel once it can serve it, while the link lasts; the asker then asks again. An older device closes the channel on `have` |

## Live channels

| Fact | Value |
|---|---|
| Channel | `live`, one `live-frame` per message, at most 16 MiB. A device opens an `app` one only toward its own devices and friends, and answers others with `refused`; a `room` one goes to any device that proves its identity |
| Opening | the opener sends `open` with a random 16-byte id and the purpose (the app's channel name, or a room ticket); the other side answers `opened`, `refused`, or `full` for a room past its guest limit or a person with 16 live channels open. The first frame is at most 1024 bytes and a channel name 128; anything else is refused |
| Messages | `message` carries the sender's count of messages so far (from 1) and the bytes; the receiver takes the next number only, skips one it already has, and answers `received` with how many its app has read, every 16 messages or 1 MiB, whichever comes first. Each message counts its bytes plus 64. A sender keeps at most 17 MiB unacknowledged, which is the largest message plus 1 MiB, so a full sender always has an ack coming once the app reads; a receiver ends the channel of a sender that goes past it |
| Datagrams | link datagrams under the channel's tag; one too big for the path goes as a `datagram` frame on the stream instead |
| Resuming | when the stream ends without `end`, the opener opens a new `live` stream (on whatever link reaches the device) and sends `resume` with the id and how many messages its app has read; the other side answers `resumed` with its own count, and both send again every message after the count they were told. After 60 s without one the channel is gone; `refused` ends it at once |
| Ending | `end`, then the stream closes |

## Rooms

| Fact | Value |
|---|---|
| Ticket | a `room-ticket`: room id, host device, the host's address when it fits in 512 bytes (direct addresses dropped first), and a random 16-byte secret. Valid while the room is open and until the host renews it; no expiry |
| Joining | the guest opens a `live` channel to the host device with purpose `room` and the ticket bytes; the host compares them in constant time with its current ticket, refuses a removed person, and answers `full` past the limit. A device that opens again gets its old seat |
| Seats | slot 0 is the host, 65535 means everyone, guests take the next free slot after the last one given, from 1 to 1023 and round again, so a late packet doesn't name someone new; a guest ignores a longer roster. At most 64 guests wait for approval, the next is answered `full` |
| Messages | each live message is a `room-frame`. Guest to host `say` names the recipient's slot; host to guest `say` names the sender's. `roster` gives the guest its slot and every seat (away, the selected path to the host), sent on each change and at most every 2 s for path changes alone; a roster not yet sent is replaced by the next one. `removed` or `closed` comes before the host ends the channel |
| Datagrams | a 2-byte big-endian slot (recipient from a guest, sender from the host), then the payload |
| Away | a guest whose live channel is resuming is away; past the 60 s grace its seat is free, and at once when 17 MiB wait for it. A guest whose window is full and who clears less than 1 MiB in 20 s loses its seat too |
| Public rooms | host and each guest run a fresh person and device kept in memory, on their own endpoint with direct paths off (relays only); their handshake credential is that person's self-signed device list, and they admit any identity whose list verifies. The host seats a guest only after approval, so a guest waits for its first `roster`; a denied guest gets `removed` |
| Announcements | content is a `room-notice` (the ticket, the app's details, guests seated, the limit); `d` is the room id in hex, which is Digest(`"announced room"`, the public key of the event's one-time author); a reader drops an announcement whose room id, in `d` or in the ticket, isn't its author's. The host sends it again every 2 min with a 5 min expiry, after each change, and once more with an expiry of now when the room closes |

## Voice in a room

| Fact | Value |
|---|---|
| Channel | the guest opens a `media` channel to the host beside its `live` one and opens it again whenever it ends, until it leaves voice. One `media-frame` per message, the first a `hello` of at most 256 bytes within 10 s with version 1, the room and whether it is muted. The host answers with `people`, or `refused` when the guest has no seat, voice is off or the version is another, and closes. Closing the channel leaves voice |
| People | `people` lists every slot in voice, with muted and silenced, on each change; one not yet sent is replaced by the next. The guest sends `muted` when it changes |
| Voice | a datagram: kind 1 (one byte), the speaker's slot (big-endian u16, ignored from a guest), the frame's number (big-endian u32), loudness 0 to 127 (one byte), then 1 frame of Opus up to 400 bytes. Another kind or a longer one is dropped, and so is one from a slot that isn't in voice or is silenced |
| Forwarding | the host drops what a muted or silenced guest sends and more than 75 frames a second (30 at once), and passes on the 4 loudest: a speaker keeps its place until 400 ms after its last frame, or until someone at least 6 louder takes the quietest place; a place's loudness falls by 2 per quieter frame |

## A shared game

On the same `media` channel, in a call and in a room's voice. Each side says its part on the line it sends voice on, and says it again on a new one.

| Fact | Value |
|---|---|
| Notes | `share` messages of at most 1024 bytes. `slot` is 0 in a call; in a room it is the other end: whom a guest means, or who the host passes on for. A note not yet sent is replaced by a newer one of the same kind and slot. The player sends `offered` to everyone (`held`: only voice gets through) and `ended`; a viewer sends `watch`, `refresh` when it lacks a picture (at most one per 500 ms, doubling to 4 s), and `watch` again whenever `offered` comes without `held`; the player gives and takes `pad` |
| Picture | one one-way stream each, reset 250 ms plus a round trip after it began: 4 (one byte), slot (big-endian u16), number (big-endian u32, one higher each picture), time in ms (big-endian u32), whole 1 or 0 (one byte), then the encoded picture. After one that didn't arrive the sender goes on with the next whole one. A viewer puts them in order, waits up to 200 ms for a missing one, then for a whole one |
| Sound | a datagram: 2, slot, number, time as above, then up to 1000 bytes |
| Input | a datagram: 3, slot, number of the newest state, then up to 4 states, newest first, each with a length byte and up to 64 bytes. Taken only from a viewer with a pad; the player lets go for it after 150 ms without one |
| In a room | the host sends each guest who watches the pictures and sound it got once from the player, and drops and asks per guest |
| Default relays | while the selected path is one of Burrow's own relay list, `offered` says `held` and pictures and sound stay back |

## Calls

| Fact | Value |
|---|---|
| Channel | a device in a call opens a `media` channel to every active device of the conversation's people, its own included, and opens it again when it ends (250 ms, doubling to 30 s, at once when a link comes up). `hello` has place `conversation`: the pair or group scope and `joined`, when this device joined in ms. The open channel says it is in the call; closing it leaves |
| Letting in | the receiver answers an empty `people` when it takes the channel, and `refused` with a close unless the scope is one it shares with that person and the device is active in it, and checks again on each membership change. It takes the channel whether or not it is in the call itself |
| Voice | the same datagram as in a room, slot 0, sent only to devices whose own channel is open; more than 75 frames a second (30 at once) are dropped |
| One device | when another device of the same person joined later (`joined`, then device id), this one leaves. A device joining a call takes a later `joined` than everyone it knows to be in it |
| Eight people | everyone counts the first 8 people by `joined`, then device id, as in the call; who is past them neither hears nor is heard, and leaves once it sees that. Only people who join at the same moment can get that far, others find the call full |
| Start | who joins a call nobody is in sends a `burrow.chat` message with app payload kind `burrow.call`, version 1, bytes: a CBOR uint, the ms until which it rings (60 s ahead; a later one counts as 60 s from when the device first sees the message) |
| Doorbell | who sent the start rings each device of the others that hasn't answered `people` within 2 s, for a call |
| Answered | own record `burrow.calls-answered` (maximum): key the CBOR `log-scope`, value 5 s past the end of the ringing that was declined or joined, which a device may write before the start has reached it; a start that ends before it doesn't ring |

## Links

Each device is an iroh endpoint (ALPN `burrow/1`) whose Ed25519 key is Derive(`"endpoint key"`, device signing seed). TLS 1.3 key exchange is X25519MLKEM768 only; there is no 0-RTT.

The dialer opens the first bidirectional stream. On every stream, a message is a big-endian u32 length and that many bytes. The handshake runs on the first stream, each message a wire item:

| # | From | Item |
|---|---|---|
| 1 | dialer | `hello`: `{oldest, newest, suites, device, signer, credential}`; protocol versions it accepts, its suites, its `PeerDevice`, its hybrid verifying key and an opaque credential the other side's device directory checks |
| 2 | listener | `hello`, sent only once the dialer's hello names a device its directory admits |
| 3 | both | a hybrid `signature` with purpose `"link handshake"` over the item `transcript`: `{role (0 dialer, 1 listener), dialer (hello bytes), listener (hello bytes), version, suite, binding}`, where version is the highest both accept, suite the best shared one, and binding 32 bytes of TLS keying material exported with label `"tls exporter"` and an empty context |
| 4 | both | `ready`: `{version}`, sent once the other side's signature verifies; the dialer sends first |

The protocol version is 3. Version 1 had other group changes, kept messages and removal ends, version 2 a push target of one URL; no two of them talk, and each side learns from the `hello` which one needs the update.

Nothing else is sent or read before both `ready`s. A refusal closes the connection with application code 1; code 2 means the listener keeps its own dial to the dialer instead (see `docs/design.md`); code 0 is a normal close.

After the handshake every new stream is a channel: the opener sends `channel-header` `{name, tag}` and then messages. Datagrams are the channel's tag as a big-endian u32 followed by the payload. A one-way stream carries one frame, the tag in front in the same way and at most 1 MiB with it, and at most 32 are open at once. A datagram whose tag no open channel has is dropped. A frame can overtake its channel's header, so it waits unread up to 2 s for someone to read frames on that channel; after that, or when the reader has stopped, it is refused, and one not whole after 30 s is given up. Frames of 64 KiB or more count as 1 MiB each against the 32 MiB of large messages a link takes in at once. A channel message is at most 16 MiB.

## Boards

A slot is a 32-byte secret; each board derives its own key from it with the purposes below. Values are at most 960 bytes.

| Board | Record |
|---|---|
| Mainline DHT | BEP44 mutable item, Ed25519 seed Derive(`"board dht key"`, slot), no salt, `seq` as given |
| pkarr | the pkarr relay format (64-byte signature, big-endian i64 `seq`, DNS packet with one NULL record, type 10, holding the value), Ed25519 seed Derive(`"board pkarr key"`, slot) |
| Nostr | kind 30078, author secret Derive(`"board nostr key"`, slot), tag `d` = hex Derive(`"board nostr tag"`, slot), content base64 of big-endian i64 `seq` ‖ value |

Public-room announcements are Nostr events of kind 30078 by a one-time key: tags `d` (room), `expiration` (unix seconds, NIP-40), one `t` per topic (hex Digest(`"announcement topic"`, topic)) and a NIP-13 `nonce`; content is base64 of at most 2 KiB of app bytes. Readers ignore events whose id has fewer leading zero bits than they require (20 by default) or whose expiry has passed.

## Mail

A mail is PGP/MIME (`multipart/encrypted`): the second part is an ASCII-armored OpenPGP message, SEIPD v1 with AES-256, its session key protected by a password (iterated S2K, SHA-256) that is the caller's 32-byte key. Subject is `[...]`; nothing else in the headers says what is inside.
