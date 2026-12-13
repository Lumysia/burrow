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

## Links

Each device is an iroh endpoint (ALPN `burrow/1`) whose Ed25519 key is Derive(`"endpoint key"`, device signing seed). TLS 1.3 key exchange is X25519MLKEM768 only; there is no 0-RTT.

The dialer opens the first bidirectional stream. On every stream, a message is a big-endian u32 length and that many bytes. The handshake runs on the first stream, each message a wire item:

| # | From | Item |
|---|---|---|
| 1 | dialer | `hello`: `{oldest, newest, suites, device, signer, credential}`; protocol versions it accepts, its suites, its `PeerDevice`, its hybrid verifying key and an opaque credential the other side's device directory checks |
| 2 | listener | `hello`, sent only once the dialer's hello names a device its directory admits |
| 3 | both | a hybrid `signature` with purpose `"link handshake"` over the item `transcript`: `{role (0 dialer, 1 listener), dialer (hello bytes), listener (hello bytes), version, suite, binding}`, where version is the highest both accept, suite the best shared one, and binding 32 bytes of TLS keying material exported with label `"tls exporter"` and an empty context |
| 4 | both | `ready`: `{version}`, sent once the other side's signature verifies; the dialer sends first |

Nothing else is sent or read before both `ready`s. A refusal closes the connection with application code 1; code 2 means the listener keeps its own dial to the dialer instead (see `docs/design.md`); code 0 is a normal close.

After the handshake every new stream is a channel: the opener sends `channel-header` `{name, tag}` and then messages. Datagrams are the channel's tag as a big-endian u32 followed by the payload. A channel message is at most 16 MiB.

## Boards

A slot is a 32-byte secret; each board derives its own key from it with the purposes below. Values are at most 960 bytes.

| Board | Record |
|---|---|
| Mainline DHT | BEP44 mutable item, Ed25519 seed Derive(`"board dht key"`, slot), no salt, `seq` as given |
| pkarr | the pkarr relay format (64-byte signature, big-endian i64 `seq`, DNS packet with one NULL record, type 10, holding the value), Ed25519 seed Derive(`"board pkarr key"`, slot) |
| Nostr | kind 30078, author secret Derive(`"board nostr key"`, slot), tag `d` = hex Derive(`"board nostr tag"`, slot), content base64 of big-endian i64 `seq` ‖ value |

Public-room announcements are Nostr events of kind 30078 by a one-time key: tags `d` (room), `expiration` (unix seconds, NIP-40), one `t` per topic (hex Digest(`"announcement topic"`, topic)) and a NIP-13 `nonce`; content is base64 of at most 1 KiB of app bytes. Readers ignore events whose id has fewer leading zero bits than they require (20 by default) or whose expiry has passed.

## Mail

A mail is PGP/MIME (`multipart/encrypted`): the second part is an ASCII-armored OpenPGP message, SEIPD v1 with AES-256, its session key protected by a password (iterated S2K, SHA-256) that is the caller's 32-byte key. Subject is `[...]`; nothing else in the headers says what is inside.
