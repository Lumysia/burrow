# Protocol

Wire facts another implementation needs. Everything not listed here is not on the wire yet.

## Encoding

Shapes are in [wire.cddl](wire.cddl) (CDDL, RFC 8610), with a fixture per rule that CI checks against both the schema and the code.

CBOR (RFC 8949), deterministic form: definite lengths, shortest integers, map keys sorted by encoded bytes. Only string-keyed dictionaries are maps; a dictionary with any other key type is an array `[k1, v1, k2, v2, …]` and a set an array, both sorted by the encoded key or element. A decoder checks the size limit first, reads one item at most 64 deep, and rejects duplicates, unsorted entries, trailing bytes, any other encoding, and integers outside the field's range. Unknown map keys are ignored.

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
| Fork | two different bodies for one scope, author and sequence, or a `previous` that doesn't match: the log stops there |
| Pair scope | `log-scope` `pair` holds the two person ids in byte order |
| Record change | its dot is `origin.dot` when present (a copy in a pair scope), else (author, sequence) of its entry, and its time likewise; `set.replaces` and `remove.observed` list dots of the writer's own person only, and an origin must be one too |
| Channel | named `sync`, opened by the lower device id on a link; one `sync-frame` per channel message, at most 576 KiB |
| Exchange | each side sends `holdings` for every scope it shares with the other; each pushes `entries` the other lacks, in sequence order, and answers received entries with fresh `holdings`. A `holdings` report never lowers what the sender believes the other holds; a `want`, sent once after a membership change, sets it exactly, so entries refused under an older end are sent again |
| Prune note | `pruned` lists sequence ranges below its own; holders delete those entries and count the ranges as held |
| Sender key statement | `senderKey` with the envelope key id (`"envelope key id"` digest of the seed) and the reader devices; the seed is sealed with purpose `"sender key"` to the recipient's sealing key, additional data the CBOR array `[statement entry id, recipient sealing key id]` |
| Envelope | ChaCha20-Poly1305 of a `parcel-item` under the sender key; additional data Digest(`"entry envelope"`, CBOR of the key id) bytes. A `holdings` item is the key author's report for the key's scope; an `entry` must belong to that scope |

## People

Shapes: `listed-device`, `device-listing`, `signed-device-list`, `device-label`, `receiving-key`, `device-end` in [wire.cddl](wire.cddl).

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
| Kinds | `burrow.device-label` (record, latest per key, own; key the device id bytes, value `device-label`), `burrow.receiving-key` (record, per device, own and friends; value `receiving-key`), `burrow.device-list` (message v1, a `signed-device-list`), `burrow.device-end` and `burrow.device-held` (message v1, a `device-end`); all kept forever |
| Receiving key | renewed every 7 days; sealed to only while under 8 weeks old |
| Removal | the keeper appends the new list, then a `burrow.device-end` per removed device with its own position, to every scope it is in. A device that holds more of the removed one in a scope appends `burrow.device-held` with its position; the keeper answers with a `burrow.device-end` at that position. A device's end in a scope is the highest valid `burrow.device-end`, or what this device held when it learned of the removal if that is higher |
| Valid end note | its entry's `basis` is the id of a list of the device's person that names the entry's author as keeper and doesn't list the device |
