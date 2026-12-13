# Protocol

Wire facts another implementation needs. Everything not listed here is not on the wire yet.

## Encoding

CBOR (RFC 8949) of the Swift `Codable` shape, in the deterministic form: definite lengths, shortest integers and lengths, map keys sorted by their encoded bytes, sets and dictionaries whose keys aren't strings as arrays sorted by each element's (each key's) encoded bytes. A decoder checks the size limit first, reads exactly one item at most 64 levels deep, rejects duplicate keys, trailing bytes and any encoding but the deterministic one, and rejects integers out of the field's range.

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
