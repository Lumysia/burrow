# Groups

How Burrow's groups work: membership, keys, the entries members exchange, and what each piece came from. The wire format is in [protocol.md](protocol.md#groups); the plan around it in [design.md](design.md).

## Where the pieces come from

Burrow vendors two of [p2panda](https://github.com/p2panda/p2panda)'s crates, 0.8.2 (MIT OR Apache-2.0), under `vendor/`, each with an `UPSTREAM.md` listing every change so upstream fixes can be carried over by hand:

- **p2panda-auth**: membership and access levels as a causal graph of operations, with concurrent changes resolved the same way on every member ("strong remove": a member removed concurrently with their own changes loses those changes, mutual removals remove both). It does no cryptography. Burrow defines the two traits it took from `p2panda-core` locally, and adds one condition, "may add members", so a member who is not an admin can be allowed to add people.
- **p2panda-encryption**: a decentralised continuous group key agreement (DCGKA, after [Weidner et al.](https://eprint.iacr.org/2020/1281.pdf)) with two schemes on top. Burrow uses its *data scheme*: group secrets handed to members over pairwise channels ("2SM"), new ones on every removal. Its classical primitives are replaced (below); its DCGKA, its two-party channel and its tests are unchanged and pass. It has not had a security audit, and says so.

`p2panda-spaces` is not vendored: it is tied to p2panda's Ed25519 operation headers and store. Burrow's `src/groups/` follows its design (an auth graph plus a key agreement, operations ordered causally) on Burrow's own identities and signatures.

### What replaced the classical cryptography

| Upstream | Burrow |
| --- | --- |
| X25519 identity and prekeys (`crypto/x25519.rs`) | A key pair is an X-Wing KEM key and a hybrid signing key (ML-DSA-65 and Ed25519). A device's identity key in a group is its own device KEM and signing key, the ones its signed device list names, so the list certifies it |
| X3DH (`two_party/x3dh.rs`) | The SC-AKE of Hashimoto et al. (below) |
| HPKE for later 2SM messages (`crypto/hpke.rs`) | X-Wing and ChaCha20-Poly1305, the recipient's key and the encapsulation bound into the key derivation |
| XEdDSA on prekeys (`crypto/xeddsa.rs`) | The device's hybrid signature, over the prekey and its lifetime (upstream signs the key alone, so a lifetime could be stretched) |
| ChaCha20-Poly1305, XChaCha20-Poly1305, HKDF-SHA256 | Kept: symmetric, 256-bit keys |

Sizes grow: a prekey bundle is about 6 KB, a first message between two devices about 10 KB and every later one carries a 1,120-byte encapsulation, so a new group secret for 50 devices is about 60 KB once channels are open. Fine for groups of friends; a group holds at most 64 people.

### Domain separation

A device's KEM and signing keys serve both Burrow's own protocols and its groups. Every use has its own label, so nothing made for one is valid in another:

- Signatures carry their context inside the signed message (`"burrow hybrid signature" ‖ suite ‖ context`, see protocol.md). Groups sign under `"group entry"` (entries), `"p2panda signature"` (prekeys) and `"burrow sc-ake"` (the session id of a first message); Burrow's own contexts are `"device list"`, `"handshake listener"`, `"handshake dialler"`, `"burrow item"` and the rest, none shared.
- Every X-Wing shared secret goes through `derive(suite, label, ...)` with a label of its own before it keys anything: `"p2panda seal"` (2SM), `"burrow sc-ake ext"` (first messages), `"item key"` (items), `"seal"` (Burrow's sealing). A ciphertext made for one opens to a different key under another.

## Members: people and devices

The auth graph has seats as members: a seat is named by the person id it was added under, holds that person's current device list, and is the author of their entries; roles say what a seat may do. The key agreement has devices as members, because each device holds its own keys. A group's devices are the devices on the lists its seats hold. Apps see people, not seats: a member is shown as the person whose list the seat holds.

| Role | Reads | Posts | Adds people | Removes people, changes roles |
| --- | --- | --- | --- | --- |
| Reader | yes | | | |
| Member | yes | yes | | |
| Inviter | yes | yes | as Readers or Members | |
| Admin | yes | yes | with any role | yes |

Anyone may leave. People in a group need not be friends: an add carries the added person's signed device list and a prekey bundle for each of their devices, so every member can check the newcomer and open a channel to each device. When a person's device list changes, their keeper device tells each of their groups (`Devices`): new devices are welcomed, removed ones are cut off by a new group secret. A device that learns of a group from its own or a friend's device but lacks its first entry asks that device for everything (an empty `Have`), so a device linked after a group exists joins it the next time it meets one of the group's devices.

### Rollovers and recovery

A rollover gives a person a new identity, and a recovery from the phrase is a rollover too, so a seat follows them with `Moved { seat, chain, person }`: the rollover statements and lists from the seat's holder to the new identity (at most four links, each signed by both the old and the new root), and the new person with prekey bundles. Any member's device may write it, since the chain is the authority: the person's own devices after a rollover, or a friend's device that followed their rollover or recovery (a recovered device holds no group, so a friend in the group brings it back). It welcomes the new devices, rotates the group secret away from devices left behind, and keeps the seat's role. From then on the seat takes only lists of the new person: someone who kept the old root can no longer sign a list or a `Devices` for it, and their devices are cut off.

Two rollovers from the same root (an owner and a thief racing) would otherwise leave members disagreeing on who holds the seat, depending on which they saw first. So each seat keeps the path of identities it held, and a `Moved` whose chain starts on that path is taken only if it agrees with it: one that only repeats the path changes nothing, one that extends it moves the seat, and one that branches off empties the seat (its devices are cut off) everywhere, whatever the order. An emptied seat is no longer shown or counted as a member, and apps hear `.groupSeatEmptied` so an admin can add the right person again. A `Moved` whose chain starts at an identity the seat never held waits, as another device's `Moved` may still be on its way. Without a friend in the group who sees the recovery, a recovered person has to be added again.
## Entries

Everything a device writes into a group is an entry, signed by that device under `"group entry"` and checked against the author's device list as the group knows it. Each device keeps two numbered feeds per group:

- **Operations** (create, add, remove, role, devices, prekey, rotate), numbered 1, 2, 3 and kept for the life of the group. Each names the auth operations it builds on (`deps`: the heads of the auth graph when it was written). A device applies a device's operations in order, and only once everything they name is applied.
- **Data** (messages, the group's name, posts, comments, likes), numbered separately and kept 30 days. Each names the last operation its device had written (`after`) and the auth heads, and is encrypted under a group secret it names. A member reads it once it holds that secret and its author was allowed to post at the heads it names, and not past a cut (below).

Entries dated more than a day ahead of a device's clock wait, unstored, until that time comes, so no one can pin the group's name or keep an entry from expiring by dating it far ahead. A group secret is taken only if it is dated no later than a day after the entry that carries it, since later secrets are dated after the newest one held and one far-future date would otherwise stop daily rotation and the 30-day drop for the whole group.

### Cuts

Strong remove settles concurrent membership changes, but a data entry names its own heads, so a removed person could keep writing data that claims heads from before the removal, under secrets that are still kept. So a `Remove`, and a `Role` that takes away posting, carries a cut: for each of the seat's devices, the highest data number up to which the writer held every entry (a member cannot reserve numbers by skipping ahead). Every member refuses that seat's data above the cut unless the cut's operation is among the entry's heads or their ancestors in the auth graph, that is, unless its author had seen the removal and was let back in since. Only accepted auth operations count: an entry whose heads name anything else (a refused operation, or one that is not a membership change) is refused, so the role and the cut are judged on one history no one can pad. All members decide the same way, and what is lost is what the removed person wrote concurrently that the remover had not yet seen.

Devices compare what they hold with `Have` (per device: the highest operation number held without gaps, and for data the highest number with the gaps below it) and send each other what is missing. Any member's device can pass on any entry, since entries are signed by their authors, so the device that links two others need not be online.

## Keys

Each operation that makes a new group secret (create, remove, a device list that drops a device, rotate) hands it to the devices that are current at that moment, over 2SM, in the same entry. Each add hands the newcomer's devices every secret the adder still keeps. Entries record publicly which devices a secret went to, so every member knows, for each secret, who holds it.

A device posts under the newest secret (in a causal order all members compute the same way) that is held by exactly the current devices: no one who has left, and everyone who is in. If there is none, because someone left on their own, or an add and a removal crossed, or a secret came from someone removed at the same time, it first writes a `Rotate` with a new secret for the current devices. The same happens when the newest secret is a day old. So:

- **Removal rotates**: a removed person's or device's next message from the group is under a secret they never got.
- **Coarse forward secrecy**: secrets change at least daily while a group is used, and every device drops secrets older than 30 days, as long as entries are kept. A device that is taken later opens at most the last 30 days of what it recorded. Per-message forward secrecy (p2panda's message scheme) was given up for robustness: data entries open whenever their secret arrives, in any order and from any member, which suits devices that are often offline.
- **History for newcomers**: someone added reads back what the group still keeps (up to 30 days).
- **Committing encryption**: a data entry's ciphertext starts with `derive(suite, "group data commitment", [secret, nonce])`, which is also the AEAD's associated data, and the whole entry is signed, so it opens to one plaintext for every member (ePrint 2026/240).

## Concurrency

Membership changes made at the same time converge: p2panda-auth orders and resolves them the same way everywhere (strong remove). Secrets need no agreement: a member reads any entry under any secret it holds, and the "held by exactly the current devices" rule makes the next poster heal any gap. Two devices that both heal at once each write a `Rotate`; both are read.

An operation that a member refuses (its author lacked the right, or a duplicate `Devices` for a list already taken) still has its 2SM messages read, so channels never fall out of step; its secret is never posted under by those who refused it.

## The two-party handshake

DCGKA's two-party channel (2SM) opens with X3DH upstream. Burrow replaces it with the Signal-conforming AKE of Hashimoto, Katsumata, Kwiatkowski and Prest, ["An Efficient and Generic Construction for Signal's Handshake (X3DH): Post-Quantum, State Leakage Secure, and Deniable"](https://eprint.iacr.org/2021/616) (PKC 2021, J. Cryptology 2022), the construction from an IND-CCA KEM and a signature scheme (not its deniable variant). It follows the paper's protocol and the authors' reference implementation ([post-quantum-state-leakage-secure-ake](https://github.com/post-quantum-cryptography/post-quantum-state-leakage-secure-ake), `offer`, `accept`, `finalize`).

Why this one:

- [PQXDH](https://signal.org/docs/specifications/pqxdh/) adds a KEM to X3DH for post-quantum secrecy, but, as its specification says, "still relies on the hardness of the discrete log problem for mutual authentication". Burrow has no Diffie-Hellman keys to give it.
- K-Waay (Collins, Huguenin-Dumittan, Nguyen, Rolin and Vaudenay, "K-Waay: Fast and Deniable Post-Quantum X3DH without Ring Signatures", USENIX Security 2024) needs split-KEMs, for which there is no maintained implementation, and receivers that verify handshakes in batches.
- The SC-AKE needs exactly what Burrow has: an IND-CCA KEM (X-Wing) and a signature scheme (the hybrid ML-DSA-65 and Ed25519 signature), and authenticates both sides itself, which is more than DCGKA asks of 2SM (it assumes authenticated messages).

The protocol, with A the device whose prekey is used and B the device that opens the channel:

1. A has long-term keys `lpk_A = (ek_A, vk_A)`: its device KEM key and its device signing key. It makes a prekey `(ek_T, dk_T) = KEM.Gen()`, signs it with its lifetime, `σ_A = Sign(sk_A, ek_T ‖ lifetime)`, and publishes `(ek_T, lifetime, σ_A)`.
2. B checks `σ_A` under `vk_A` and the lifetime, encapsulates to A's long-term key and to the prekey, `(K, C) = KEM.Encap(ek_A)` and `(K_T, C_T) = KEM.Encap(ek_T)`, and sets `sid = id_A ‖ id_B ‖ lpk_A ‖ lpk_B ‖ ek_T ‖ C ‖ C_T`.
3. `K_1 = Ext_s(K)`, `K_2 = Ext_s(K_T)`, and `k ‖ k̃ = F_{K_1}(sid) ⊕ F_{K_2}(sid)`, with `|k̃|` the length of B's signature.
4. B signs `σ_B = Sign(sk_B, sid)`, sends `(C, C_T, c = σ_B ⊕ k̃)`, and keeps `k` as the session key.
5. A decapsulates both, recomputes `sid`, `k` and `k̃`, recovers `σ_B = c ⊕ k̃`, checks it under `vk_B`, and keeps `k`.

Instantiation:

- `KEM` (and the paper's weaker `wKEM`, used for `ek_T`) is X-Wing, IND-CCA for both.
- `Sign` is the device's suite-1 signature: ML-DSA-65 and Ed25519, both must verify.
- `id_A`, `id_B` are 32-byte digests of each side's long-term keys, `derive(suite, "p2panda public key", [lpk])`; `lpk` is the KEM key and the signing key, each length-prefixed.
- `Ext_s(K)` is `derive(suite, "burrow sc-ake ext", [K, C, lpk of the key encapsulated to])`, the paper's public seed `s` being that fixed label.
- `F` is BLAKE3 in keyed mode with extendable output, keyed with `K_1` or `K_2`, over the label `"burrow sc-ake prf"` and `sid`. It has to give `|k| + |σ_B|` bytes (32 + 3,373). The reference implementation computes `F` with HMAC-SHA256, which gives at most 32 bytes, so its pad covers only the start of a long signature; Burrow does not copy that.

Deviations, each to be checked in review:

- **Prekeys.** The paper's `ek_T` is ephemeral. Groups use one signed prekey per device (the data scheme's long-term bundle), valid 180 days and replaced after 30 (`Prekey` entries), as X3DH's signed prekey; the device keeps the old one until it expires, so a first message made from an older bundle still opens. While a prekey is reused, the state-leakage and forward-secrecy guarantees for first messages are those of X3DH's signed prekey. The vendored crate's one-time prekeys belong to the message scheme, which Burrow does not use.
- **After the first message**, 2SM upstream seals later messages with HPKE to keys the other side rotates. Burrow seals them with X-Wing (KEM plus ChaCha20-Poly1305), and their senders are authenticated by the signed entry that carries them, as DCGKA assumes.

## Reaching each other

A group does not split when the member who links two others is offline:

- Friend links: a device passes a group's entries to member devices it has sessions with, and every device asks every member device it meets for what it lacks.
- Group sessions: a device dials a member who is not its friend with the `Group` purpose. The listener admits only devices on the current lists of its groups' people, and the dialler proves it holds one of the group's two newest secrets with a token bound to the session. Such a session carries only that group's entries and closes when the device leaves the group.
- Group addresses: each device publishes its address record under a key derived from its group's newest secret, the same sealed record as a friend's address, so members find each other without a common friend online. Removing a member rotates the secret, so a removed member can neither read new entries nor find the others' new records. What members do learn about each other is inherent to being in a group with someone: person ids, device lists and device addresses, while they are members.

Before adding a person, the adder needs a prekey bundle for each of their devices: friends and one person's devices hand theirs to each other when they meet. Attachments in a group are fetched with the `Blobs` purpose from the author's devices or any member's who has them: a listener lets in the devices of its groups' people and serves a blob only to members of a group it was sent in.

## Moments

A moment is a post (a line of text and attachments) for an audience the author picks, with comments and likes. There are two kinds, by audience:

- **To friends** (all of them, or some): the author signs a note, `Post`, and sends it to each friend in the audience as an item of its own (kind 2), the way a direct message travels, so it waits for devices that are away and is seeded by mutual friends. A friend's comment or like is a note too, signed by their device and sent to the author. The author's device that posted the moment passes each reaction on to the rest of the audience. A reader shows a reaction only if it can check the note's signature, that is, only if the reactor is the reader's friend or the reader themselves: as in other friends circles, people see the comments and likes of mutual friends and nothing of strangers, and the audience is never shown to anyone. The author can delete a moment (`Delete`).
- **To a group**: a `Post` in the group's data, and comments, likes and deletes as group data naming it. Every member sees everything, as in the group's chat.

Moments are kept 30 days. Their attachments are fetched from the author's devices, or for a group from any member who has them.

## What this does not cover yet

- A secret's recipients are what its writer claims; a member who lies about them only hurts their own group's healing.
- A device away for more than 30 days misses what was written while it was away beyond that window.
- The device that posted a friends moment passes reactions on; if that device is gone, reactions reach only the author.
- Anyone who ever held one of a seat's roots can empty that seat with a rollover of their own, at any time; they can never take it.
- A member that opened a removed person's concurrent post before the removal reached it keeps showing it, while members that got the removal first never show it.
