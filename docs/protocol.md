# Protocol

Wire facts another implementation needs. Everything not listed here is not on the wire yet.

## Encoding

CBOR (RFC 8949) of the Swift `Codable` shape, map keys sorted. A decoder reads exactly one item, checks the size limit first and rejects trailing bytes.

## Identifiers

32 bytes. Text form: Crockford base32 (`0123456789abcdefghjkmnpqrstvwxyz`), lowercase, no padding, 52 characters; input accepts upper case and reads `o` as `0`, `i` and `l` as `1`. A friend code is the first 16 characters (80 bits) of the person id, upper case, grouped `XXXX-XXXX-XXXX-XXXX`; its short code is the first two groups.

## Suite 1

`frame(purpose, parts…)` = `"burrow"` ‖ suite as big-endian u16 ‖ for the purpose label and then each part: its length as big-endian u64 ‖ its bytes.

| Operation | Construction |
|---|---|
| Digest | SHA-256(frame(purpose, parts…)) |
| Derive | HKDF-SHA256, input key material = secret, salt = `"burrow suite 1"`, info = frame(purpose, parts…), 32 bytes unless stated |
| Signing key from a 32-byte seed | ML-DSA-65 seed = Derive(`"ml-dsa-65 seed"`, seed); Ed25519 private key = Derive(`"ed25519 seed"`, seed) |
| Signature | both sign frame(`"hybrid signature"`, purpose label, message); ML-DSA without a context string |
| Verifying key digest | Digest(`"verifying key"`, ML-DSA public key, Ed25519 public key) |
| Sealing key from a 32-byte seed | X-Wing private key with that seed (draft-connolly-cfrg-xwing-kem) |
| Seal | HPKE base mode, KEM X-Wing (0x647a), HKDF-SHA256, AES-256-GCM; info = frame(`"sealing key"`, purpose label); additional data as given |
| Envelope | ChaCha20-Poly1305, random 12-byte nonce; bytes are nonce ‖ ciphertext ‖ tag |
| Recovery phrase | BIP 39, English list, of the 32-byte root (24 words) |
| Comparison words | the first 11-bit groups of Digest(`"comparison words"`, transcript), as BIP 39 English words |

`Tests/BurrowCoreTests/Vectors/suite-1.json` holds a seed, the values derived from it, and a signature, sealed box and envelope that must keep verifying and opening.
