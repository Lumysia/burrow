# Burrow design

Burrow is a friends circle with no servers: people, their devices, friends, groups, messages and posts, peer to peer. This note is the plan. What already exists is marked **(0.1)**, everything else is planned and may still change before it ships.

## Goals

- Nobody runs a server for it. Nothing to sign up for, nothing to shut down.
- One person, several devices. Friends see the person, not the phone.
- Confidential against someone who records traffic today and has a quantum computer later, and against weaknesses in elliptic curves on their own.
- Small enough to read. Seams only where a real second option exists.
- A stable API for apps built on it, with breaking changes announced in the changelog.

Not goals: anonymity against a global observer (use Tor or Veilid for that), large public groups, or storing things for strangers.

## What 0.1 does

**A player is a key pair (0.1).** Made on the device, kept in the Keychain or a file only the user can read. The public key is the identity. An invite link (or its QR code) carries the whole key, which is what makes adding someone from it safe. A short friend code from a hash of the key is for recognising someone, and it is not proof: it is short on purpose. Forgetting the identity deletes the key and the friends list, and what was published expires from the DHT within hours.

**Transport: iroh (0.1).** [iroh](https://github.com/n0-computer/iroh) gives QUIC connections dialled by public key, with hole punching and a relay when punching fails. Datagrams for real-time traffic, streams for everything else. Compared with the others: libp2p's public relays only help set up hole punching and about a third of punches fail; Tailscale needs an account and a control server; WebRTC has free STUN but no free TURN.

**Discovery: the Mainline DHT (0.1).** Signed records on BitTorrent's DHT, run by millions of peers. No DNS server of ours or n0's.

**Relays (0.1).** The one piece someone has to run. n0's public relays are free but rate-limited and meant for development. Apps use them by default and say so, and take the user's own relays, or none, instead. A relay only ever sees encrypted traffic.

**Friends (0.1).** Requests, accept, decline, remove and presence, sent directly between friends. Blocks are local: a blocked key's connections are refused.

**Mailbox (0.1).** For someone who is offline: four DHT slots whose keys anyone can derive from the recipient's key, each holding a letter sealed to the recipient and signed with the time it was written. Readers drop letters older than 30 days and any not newer than the last from the same sender, so a replayed copy does nothing. A slot can be overwritten or jammed by anyone, which is why direct delivery comes first and the mailbox is a fallback.

**Rooms (0.1).** A topic and a passphrase name a room: the DHT key is derived from both with Argon2id, salted with the topic. The host publishes its key there, dated and signed. Members dial the host, who forwards datagrams and streams between them and tells everyone who is in the room. A connection keeps itself alive every second and counts as gone after 15 quiet seconds. A member who drops dials again with a growing wait and keeps their place for a minute. Anyone who knows the passphrase can publish a record naming themselves, so a passphrase is as private as the people it was given to. Rooms of friends skip the passphrase: a friend's open room is in their presence.

In 0.1 a room also carries a local bridge for the app Burrow came from (a game engine's virtual LAN on 127.0.0.1). 0.2 moves the bridge into that app and gives rooms a plain datagram and stream API.

## Cryptography from 0.2

Harvest-now-decrypt-later is real for anything recorded today, and recent guidance pushes away from curve-only cryptography. So Burrow does not rest its trust on X25519 or Ed25519 alone.

**What we cannot change, we use for addressing only.** iroh endpoint ids, QUIC's raw-public-key authentication and Mainline DHT (BEP 44) record signatures are Ed25519 by protocol. Burrow treats them as addresses: a forged one can at worst cause a failed connection, never impersonation or a read.

**A post-quantum handshake on every connection.** Right after QUIC connects, both sides run a small mutual handshake before anything else:

- a hybrid KEM, ML-KEM-768 and X25519 combined in the X-Wing construction, whose shared secret keys everything that follows on the connection, datagrams and streams alike;
- hybrid signatures over the whole transcript, ML-DSA-65 and Ed25519, both of which must verify, made with the device key and backed by the device's certificate from its identity;
- a peer that fails any of it is dropped.

The pattern is a standard one (a signed-KEM handshake in the shape of Noise KK with a hybrid KEM, or HPKE plus signatures), not something new. Primitives come from audited crates only (RustCrypto `ml-kem`, `ml-dsa`, `x-wing`, or `aws-lc-rs`), checked against their test vectors. QUIC itself also gets X25519MLKEM768 key exchange if iroh lets us switch rustls to aws-lc-rs with that group. That is a bonus, not what we rely on.

**DHT records become pointers.** A DHT record carries only a pointer and a hash. The real record (presence, room, letter) is signed with hybrid signatures and sealed with the hybrid KEM, fetched directly or from seeders, and verified before use. ML-KEM public keys (1184 bytes) do not fit a DHT value (1000 bytes) or a short link, so links and records carry a hash of them, and the key itself travels over a direct connection or with seeded data.

### Crypto agility

- **Whole suites, not à-la-carte algorithms.** Suite 1 is ML-KEM-768+X25519, ML-DSA-65+Ed25519, ChaCha20-Poly1305, BLAKE3. A suite has a number and a version.
- **Negotiated, with no downgrade.** Each side offers the suites it supports and the best common one wins. The whole transcript, offers included, is covered by both signatures, so nobody in the middle can force a weaker suite.
- **A floor.** Releases raise the minimum accepted suite, and old suites are deleted, not kept forever.
- **Everything is tagged.** Keys, signatures, hashes (multihash style) and sealed items carry their algorithm, so old data still reads after a switch.
- **Key rollover.** An identity can move to new keys with a statement signed by both the old and the new keys. Friends follow it on their own.
- **Capabilities.** The handshake also exchanges what each side can do (rooms, direct messages, posts, seeding, with versions), so older and newer clients still talk and a missing feature degrades cleanly.
- **Versioned messages.** Every wire message has a type id and a version. postcard is not self-describing, so unknown types and newer versions are skipped, not fatal.
- **Seams, only where a second option is real.** Transport (iroh today), discovery sources (Mainline DHT, LAN mDNS, manual), relays, blob storage, and the seeding policy, whose caps and expiry are data, not constants.

## People and devices (0.2)

- A person has an **identity key**. Each device has its own **device key**, certified by the identity. Friends see one person. Rooms and connections use the device key, so two devices online at once never clash. Friends, name and avatar belong to the identity and travel with it.
- **First start**: "Create my player" (one tap, a made-up name, editable later) or "I already have one".
- **Adding a device**: the new device shows a QR code and a short code. An existing device scans or types it, both screens show the same few words to confirm, and the identity is handed over end to end encrypted over a direct connection. Nothing for the user to copy.
- **Recovery**: an optional recovery phrase, shown once, entered under "I already have one". No reliance on iCloud Keychain sync.
- **Devices list**: rename, remove (which revokes the device's certificate), and "Forget this player".
- **Migration from 0.1**: today's key becomes the identity, and the device gets a new device key.

## Groups, messages and posts

Groups are in scope: friends circles, group messages and group posts.

- **Direct messages**: sealed and signed end to end. Small ones can also wait in the mailbox, bigger ones are seeded (below).
- **Posts ("moments")**: a picture or a short clip with a line of text, for friends only, expiring after about 30 days.
- **Groups**: membership as signed operations every member replicates, with roles (who may add or remove). Content is encrypted with a group key that changes when someone leaves (post-compromise security) and on a timer, and a sender ratchet gives forward secrecy within an epoch. Group keys travel to each member device over the post-quantum pairwise channel.
- **Seeding**: items are encrypted for their audience and seeded by the author's devices and by friends. Friends of friends also seed, as blind relays that cannot read what they hold. Nobody seeds for strangers. No split by size: a per-person cap (smaller for friends of friends) and expiry are the only limits, and both are data the app sets.

## Prior art: adopt, adapt or own

We looked for something to build on before building more.

| Project | What it is | Fit |
| --- | --- | --- |
| [p2panda](https://github.com/p2panda/p2panda) 0.8 | Rust, MIT/Apache, on iroh. `p2panda-auth` (group membership with roles, an eventually consistent CRDT), `p2panda-encryption` (group encryption with post-compromise security and optional forward secrecy, after the DCGKA paper), `p2panda-spaces` (multi-device groups), sync, blobs, discovery, experimental UniFFI bindings | The closest match. Pre-1.0 with breaking changes per minor release. Not post-quantum: its encryption README says so plainly, and its crypto (X25519, XEdDSA, HPKE) is internal, not pluggable. Ed25519 is in its core types |
| [Veilid](https://gitlab.com/veilid/veilid) | Rust, MPL-2.0, its own routing network with private routes, versioned crypto kinds (VLD0) | Strong privacy, but a whole network to run on every phone. Its post-quantum kind (VLD1) is planned for 0.10 and the milestone had no work merged by its due date |
| [Berty / Wesh](https://berty.tech/docs/protocol) | Go, IPFS and OrbitDB, multi-device accounts, groups | Heavy on mobile, Go via gomobile, not post-quantum. Good ideas about account groups across devices |
| [Keet / Holepunch](https://holepunch.to) | JavaScript on the Bare runtime, Hypercore logs, Hyperswarm, Autobase | A different stack. Good ideas: signed append-only logs, and blind peers that store encrypted data for others |
| [Jami](https://jami.net) | C++, OpenDHT, accounts across devices | GPLv3 does not fit an MIT core |

**Recommendation: adapt.**

- **Own** what makes Burrow what it is: people and devices, the post-quantum handshake and suites, the mailbox, the seeding policy. None of the candidates has them in the shape we need, and p2panda's identity is Ed25519 at its core.
- **Adopt where it is crypto-free or already ours.** iroh stays. `iroh-blobs` for content-addressed seeding (BLAKE3-verified streaming). `p2panda-auth` for group membership if a spike confirms it works with our own ids: it is generic over the author and operation id types and does no cryptography itself, so we sign its operations with our hybrid signatures.
- **Adapt the group encryption.** `p2panda-encryption` is the design to follow, but it cannot be made post-quantum from outside. Until it has a post-quantum suite, Burrow uses a simpler scheme of the same shape: an epoch group key handed to each member device over the post-quantum pairwise channel, a new epoch on every removal and on a timer, and a hash ratchet per sender inside an epoch. If p2panda takes a hybrid suite later, we can move to it.
- **Borrow ideas**: Veilid's numbered crypto kinds (our suites), Holepunch's blind peers (friends of friends seeding what they cannot read), Wesh's multi-device account groups.

## Order

1. 0.1: the library as NX2Apple Online ships it, in its own repository.
2. 0.2: people and devices, the post-quantum handshake, suites and capabilities, pointer records, a plain room API.
3. 0.3: direct messages and seeding.
4. 0.4: groups and posts.
