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

**Discovery (from 0.2).** Finding a device means finding a small pointer: the device's addresses, sealed so that only people who know the person can read them, published under a key that changes every day and that only they can derive. The pointer is the same wherever it comes from, and several sources are asked at once behind one seam, the first answer that opens and leads to a device passing the handshake wins:

1. **Friends**: friends who are connected pass each other the addresses they know, so a circle finds itself without any public network.
2. **The local network**: iroh's mDNS address lookup (`iroh-mdns-address-lookup`, n0's crate, split out of iroh), which works with no internet at all. It answers "where is this device id" on the LAN, so it needs no pointer of ours: a device dialled by id is found there like anywhere else. It announces the device id under iroh's common service name `irohv1` rather than one of our own, so a LAN sees an iroh device, not a Burrow one; the id is an address only, but it is the same on every network, so anyone on the same LAN can recognise the device again. Apps can turn it off; behind a proxy it is off, since a proxied node has no direct paths.
3. **The Mainline DHT** (0.2): BEP 44 records under the blinded keys, read as a client, within BEP 44's sizes and republished about hourly.
4. **Nostr relays**: the same sealed pointers as events on public relays over WebSocket on 443, with a list the user can change (four well-known relays by default, picked because they took and served the records in a live check; a list is data, not a promise).

The seam is a **board**: somewhere a signed record can be put under a public key (and an optional salt) and read back, newest by sequence number. The Mainline DHT is one board and Nostr another; `Records` seals, signs and pads exactly as before and puts every record on every board at once (a put counts when one board took it), and a read asks every board at once and keeps the newest record whose signature checks. So addresses, letters, room records, link codes and recovery records all go through both. On Nostr a record is a parameterized replaceable event (kind 30078) whose `d` tag is a hash of the record's public key and salt, so a reader finds it knowing only what it already needs for the DHT; its content is the sequence number, the sealed value and the record key's Ed25519 signature, which is what readers check, since the event's own Schnorr signature is by a key anyone could make. The event's author is a key derived from the record's signing seed, so each record replaces only itself and a watcher cannot link records by author. A device stamps successive events for one record at least a second apart, because a relay keeps one of two same-second replaceable events at random. Burrow adopts the `nostr` crate for events and keys and talks to relays itself over `tokio-websockets` (already under iroh's relay client), because `nostr-sdk` brings a database, gossip and its own WebSocket stack, and its connections would not go through Burrow's proxy.

Tor (through Arti) is not planned: it is a heavy dependency for little gain over Nostr relays and relays on 443. Discovery sources and transports each sit behind one interface, so another can be added later without touching the rest.

Invite links also carry the last pointer they knew. iroh's own Mainline publishing, which puts a device's addresses in plain text under its endpoint id, is not used.

**Relays (0.1).** The one piece someone has to run. n0's public relays are free but rate-limited and meant for development. Apps use them by default and say so, and take the user's own relays, or none, instead. A relay only ever sees encrypted traffic. iroh's relay already speaks HTTPS with a WebSocket upgrade, so a self-hosted one is a web service on 443 behind any domain, path or CDN ([relays.md](relays.md)); Burrow writes no relay of its own. A relay URL may carry `?token=`, sent as iroh's bearer token, so a circle can keep its relay to itself.

**Friends (0.1).** Requests, accept, decline, remove and presence, sent directly between friends. Blocks are local: a blocked key's connections are refused.

**Mailbox (from 0.2).** For a friend who is offline: two friends share a secret made when they became friends, over the post-quantum handshake, and each leaves the other a short letter in a DHT slot only the two of them can find and open, under a key that changes every day. Readers drop letters older than 30 days and keep the newest from each friend. Direct delivery comes first; the mailbox is a fallback for short notes.

**Rooms (0.1).** A topic and a passphrase name a room: the DHT key is derived from both with Argon2id, salted with the topic. The host publishes its key there, dated and signed. Members dial the host, who forwards datagrams and streams between them and tells everyone who is in the room. A connection keeps itself alive every second and counts as gone after 15 quiet seconds. A member who drops dials again with a growing wait and keeps their place for a minute. Anyone who knows the passphrase can publish a record naming themselves as host, and guests who look the room up after that dial them and send them their traffic and addresses. So a passphrase is as private as the people it was given to; apps should say so next to the passphrase field, and not suggest one for a public room. Signing room records with the host's device key, and guests sticking to the first host they met, is in the queue. Rooms of friends skip the passphrase: a friend's open room is in their presence.

From 0.2 a room is a plain datagram and stream API between members, each with a slot number, over the same handshake as everything else; a guest proves it knows the room's secret, bound to its session, so knowing the host's address is not enough to join. The host forwards, so it sees the room's traffic. The local virtual-LAN bridge that 0.1 carried for the app Burrow came from lives in that app now, on top of this API.

## Cryptography from 0.2

Harvest-now-decrypt-later is real for anything recorded today, and recent guidance pushes away from curve-only cryptography. So Burrow does not rest its trust on X25519 or Ed25519 alone.

**What we cannot change, we use for addressing only.** iroh endpoint ids, QUIC's raw-public-key authentication and Mainline DHT (BEP 44) record signatures are Ed25519 by protocol. Burrow treats them as addresses: a forged one can at worst cause a failed connection, never impersonation or a read.

**The transport's own key exchange is hybrid too.** Under Burrow's handshake, iroh's QUIC connection runs TLS 1.3, whose key exchange iroh leaves to the TLS crypto provider. Burrow gives it aws-lc-rs (already a dependency for ML-DSA), whose first choice is X25519MLKEM768, so the transport itself resists harvest-now-decrypt-later, not only what Burrow seals on top. It still accepts plain X25519 from a peer or relay that offers nothing else, so it works with any iroh endpoint; between Burrow devices both sides offer the hybrid group and it is what they use. The cost is about 1.1 KB more in each direction of the first flight (the ML-KEM-768 key in the ClientHello, its ciphertext in the ServerHello), so the handshake takes an extra UDP packet each way but no extra round trip. The authentication inside that TLS handshake stays Ed25519, by iroh's protocol, as above.

**A post-quantum handshake on every connection.** Right after QUIC connects, both sides run a small mutual handshake before anything else:

- a hybrid KEM, ML-KEM-768 and X25519 combined in the X-Wing construction, whose shared secret keys everything that follows on the connection, datagrams and streams alike;
- hybrid signatures over the whole transcript, ML-DSA-65 and Ed25519, both of which must verify, made with the device key and backed by the device's certificate from its identity;
- a peer that fails any of it is dropped.

The pattern is a standard one (a signed-KEM handshake in the shape of Noise KK with a hybrid KEM, or HPKE plus signatures), not something new. Primitives come from maintained crates, checked against published test vectors: ML-DSA from `aws-lc-rs` (AWS-LC, whose ML-DSA is in modules submitted for FIPS 140-3 validation), X-Wing from RustCrypto's `x-wing` (on RustCrypto `ml-kem`; neither has had an independent audit). AWS-LC's ML-KEM is formally verified and FIPS-validated, but `aws-lc-rs` has no X-Wing and no key generation from an X-Wing seed, so the KEM moves there when it does. QUIC itself also gets X25519MLKEM768 key exchange if iroh lets us switch rustls to aws-lc-rs with that group. That is a bonus, not what we rely on.

**DHT records become pointers.** A DHT record carries only a pointer and a hash. The real record (presence, room, letter) is signed with hybrid signatures and sealed with the hybrid KEM, fetched directly or from seeders, and verified before use. ML-KEM public keys (1184 bytes) do not fit a DHT value (1000 bytes) or a short link, so links and records carry a hash of them, and the key itself travels over a direct connection or with seeded data.

### Crypto agility

- **Whole suites, not à-la-carte algorithms.** Suite 1 is ML-KEM-768+X25519, ML-DSA-65+Ed25519, ChaCha20-Poly1305, BLAKE3. A suite has a number and a version.
- **Negotiated, with no downgrade.** Each side offers the suites it supports and the best common one wins. The whole transcript, offers included, is covered by both signatures, so nobody in the middle can force a weaker suite.
- **A floor.** Releases raise the minimum accepted suite, and old suites are deleted, not kept forever.
- **Everything is tagged.** Keys, signatures, hashes (multihash style) and sealed items carry their algorithm, so old data still reads after a switch.
- **Key rollover.** An identity can move to new keys with a statement signed by both the old and the new keys. Friends follow it on their own.
- **Capabilities.** The handshake also exchanges what each side can do (rooms, direct messages, posts, seeding, with versions), so older and newer clients still talk and a missing feature degrades cleanly.
- **Versioned messages.** Every wire message has a type id and a version. postcard is not self-describing, so unknown types and newer versions are skipped, not fatal.
- **Seams, only where a second option is real.** Transport (iroh today), discovery sources (Mainline DHT, the LAN, friends, Nostr relays later, manual), relays, blob storage, and the seeding policy, whose caps and expiry are data, not constants.

## People and devices (0.2)

- A person has an **identity key**, made from a root that lives in two places only: the recovery phrase, and one **keeper** device (the first one, unless the role moves). Each device has its own **device key**, listed in a device list the identity signs; that signed list is every device's certificate. Friends see one person. Rooms and connections use the device key, so two devices online at once never clash. Friends, name and avatar belong to the identity and travel with it.
- **First start**: "Create my player" (one tap, a made-up name, editable later) or "I already have one".
- **Adding a device**: the new device shows a QR code and a short code. The keeper scans or types it, both screens show the same few words to confirm, and the keeper signs a new list with the new device in it and hands it over end to end encrypted over a direct connection. Nothing for the user to copy. On a device that is not the keeper, "Add a device" says to do it on the keeper, by its name, or to enter the recovery phrase.
- **Why a keeper**: a device that held the root could sign itself back onto the list after being removed, or move the person to keys it controls. With the root on one device and in the phrase, removing a stolen phone means something. The signed list itself names the keeper, so every device agrees which one it is: only that device signs list changes or a rollover, the keeper cannot remove itself (it hands the role over first), and the old keeper signs and takes the list naming the new keeper before it sends the root, so from that moment it signs nothing, whatever happens to the session. If a handover is cut short the root may sit on two devices, or the named device may have lost it; the list still names one keeper, the other does not act, and a named keeper without its root gets it back from the phrase. Verifiers accept any list the root signed, so this rule binds honest devices, not a second holder of the root. This fences honest devices only: whoever steals a root can sign whatever list they like, and the list cannot stop them. The answer to a stolen root is a rollover to new identity keys, from the phrase if need be; friends follow the rollover and drop the old identity.
- **Removed devices**: a device that is taken off the list learns it the next time it meets one of its siblings, which tells it the newer lists and closes the session. From then on it refuses to send, saying it was removed, instead of sending into the void.
- **Recovery**: the recovery phrase is strongly recommended at setup (one screen, skippable with a clear warning), entered under "I already have one". No reliance on iCloud Keychain sync.
- **When one device is left, link; recovery is for when none is.** A device that still holds the person's state is the way back: link a new device from it, and hand it the keeper role if the keeper is gone (with the phrase on a device the list names as keeper but that lost its root, `recover` puts the root back in place; it changes nothing else). Recovery starts from the phrase alone, on a device with no device list, and refuses a folder that has one, so it can never fork a person who still has a device.
- **What recovery does.** The phrase gives the old root, so the old identity A. The recovered device has none of A's state: not the device lists (it cannot sign a list that follows A's newest, since it does not know it), not the friends, not the keys. It also cannot know whether a lost device still holds A's root, so it does not continue A: it makes a fresh identity B (with a new phrase, which the person writes down; the old one only speaks for A from then on), signs a rollover from A to B with both keys, and starts B with a list naming only itself as keeper. Friends follow the rollover, so the friendship, its name and its history go on under B; nothing that A's lost devices sign later is taken by a friend who followed.
- **How friends find it.** Every person derives two things from their root: a record signing key and a sealing key. The recovery key a friend gets is the public half of the first and the second, so friends can find and read the person's recovery records but only the root can write them. Each person gives it to each friend with the friendship (in the request or the acceptance, like the finding secret; to existing friends with the keys they exchange on every meeting). A person's devices share their friends' recovery keys like the rest of the friendship. Whenever a person rolls over, the old root's record key goes to the person's devices for 30 days, and each publishes, every day, a record under it (salted with the day), sealed with the sealing key: the new person id, a hash of the rollover, and that device's address. A recovery is a rollover, so the recovered device does the same. A friend who cannot reach any device of a person looks that record up for today and yesterday, at most once an hour. If it finds one, it dials the device without showing its own device list, and the device answers with the signed rollover chain. Only if the chain starts from A's key as the friend knows it, ends at the record's person and matches its hash does the friend follow it; until then it has revealed nothing but its device's address. After an ordinary rollover the device knows the friend and they go on as after any meeting. A recovered device knows nobody, so the friend then asks to be friends again, under the name it used with the person and proving it knows the recovery key, and the recovered person sees a request to accept or decline. The friend takes an acceptance for it only from the person it followed A to. Accepting gives both sides fresh keys under B.
- **Who can find a recovered person.** Only holders of A's recovery key can find and read the record or prove the key: friends, and ex-friends who once had it. A recovery key cannot be taken back, since the phrase alone must be able to make it again. Nobody without the root can write the record, so no one can point friends elsewhere or hide the real record. What an ex-friend can still do: learn that A rolled over, B's id and a device's address for 30 days, and send a request, which the person sees with the name the ex-friend gives and declines like any other. B gets a new recovery key, which only the friends who come back receive; a person who rolls over for other reasons also gets a new one, since it comes from the new root.
- **Recovering while an old device still lives** splits the person: friends who still reach the old device never look for the record, and the old device does not learn of the recovery. That is why recovery is only for when no device is left; with one left, link from it.
- **What it does not cover.** A friend who was offline for all 30 days, or who no longer runs any device with the friendship, has to be asked again with an invite. Someone who has the old phrase can also recover A, and friends who have not followed yet take the first rollover they see; a phrase is the person, and whoever holds it can act as them. The same record covers a friend who only knows devices of the person that are gone after an ordinary rollover, which a friend who was away while the person added a device and then rolled over twice could not reach before.
- **Devices list**: rename and remove on the keeper (or with the phrase), and "Forget this player". Lists form a chain: each has a version one above the list it replaces and names that list's hash, and carries the time it was issued. Friends keep the newest list of each person with the friend, so a removed device stays refused after a restart, and they refuse a list dated more than a day ahead.
- **New keys**: a rollover statement signed by the old and the new identity key, sent to friends with the new list. The first valid rollover a friend sees for an old key wins; after it, lists signed by the old key are refused.
- **Lock order**: a node's state is three locks, always taken as `local` (this device and its list), then `history`, then `circle`; code that needs the list and the circle reads the list first and lets it go, or takes them in that order. One order means no deadlock between a list change and anything reading the circle.
- **Shared secrets have owners**: a friendship's pair secret is derived from two halves, one per person, and each half, like a person's finding secret, is changed only by that person's devices and stamped with their signed list version. Two people's lists change independently, so a single shared counter cannot order rotations from both sides; with owners, nothing is merged across people, a receiver can bound every secret by a list it verified, and a removed device's keys always lose to the ones made under the list that removed it. The pair is derived from the two halves each time it is used, never kept, so no device can hold a stale one. A device whose friend shows a newer list than it has verified asks for the lists between, and the friend sends its keys again after them, so a half is never lost while the chain is filled.
- **Migration from 0.1**: today's key becomes the identity, and the device gets a new device key.

## Under a censoring network

Some people will use Burrow behind a national firewall. The threat: deep packet inspection of every first packet, blocking by SNI, IP and port, decrypting QUIC Initial packets at scale (their keys come from the packet itself, see [Zohaib et al., USENIX Security 2025](https://gfw.report/publications/usenixsecurity25/en/)), passive blocking of traffic that looks fully random ([Wu et al., USENIX Security 2023](https://gfw.report/publications/usenixsecurity23/en/)), and running its own DHT nodes to watch who publishes what.

What Burrow shows today, honestly:

- **QUIC Initials are readable by anyone on the path.** iroh's ClientHello carries an SNI derived from the endpoint id and ALPNs naming the protocol, and its raw-public-key TLS is unusual. That is a clean fingerprint.
- **DHT records are linkable.** A record's key comes from a public key that does not change, so a watcher can follow one person over time and read the addresses in it.
- **n0's relays** live on a few well-known domains, which are easy to list and block.

What we build, in this order:

1. **Proxies for everything.** The system proxy, an HTTP proxy or SOCKS5, so someone behind a firewall can ride the proxy client they already use. Nothing goes around the proxy: with one set, the node opens no UDP socket at all (no direct paths, no port mapping, no Mainline DHT, no LAN), every connection goes through a relay over TCP, and finding friends falls to the sources that also go through it (Nostr relays, reached through the proxy, and friends). Push wake-ups resolve the target's name on the device, keep only public addresses and ask the proxy for that address, so a friend cannot aim them into the proxy's own network. iroh only speaks HTTP CONNECT to a proxy, and only for its relay connections, so the node runs a small CONNECT bridge on loopback, guarded by a random password, that tunnels through the user's proxy (HTTP CONNECT, or SOCKS5 through `tokio-socks` with the name resolved by the proxy); iroh, push wake-ups and Nostr all use it. "System" means the `ALL_PROXY`, `HTTPS_PROXY` or `HTTP_PROXY` variables, then on Apple systems the SOCKS, HTTPS or HTTP proxy from `CFNetworkCopySystemProxySettings`. A VPN app needs nothing from Burrow. Direct UDP through SOCKS5 UDP ASSOCIATE needs an iroh transport of our own (iroh's custom transports are still unstable) and is in the queue.
2. **Blinded, rotating DHT keys.** As Tor v3 onion services do: records are published under a key derived from the identity and the current time period, so watchers can neither list who uses Burrow, nor link one person's records across periods, nor read addresses (records only hold encrypted pointers, see "DHT records become pointers"). BEP 44 still signs with an Ed25519 key, the blinded one, which is fine for an address.
3. **Relays on plain HTTPS.** A relay reachable as HTTPS or WebSocket on port 443, behind any domain or CDN the user picks. No hard dependency on n0's domains.
4. **Nostr relays** as the discovery fallback (see Discovery).

The ALPN is `h3` (0.2), and that is as far as Burrow goes in looking like HTTP/3: relays on 443 are the disguise. Copying more of an HTTP/3 client's handshake is not planned.

Looking a friend up also says something. A device that looks up a friend's address record for the day tells the DHT nodes near that key, from its own IP, that it wants it; an ex-friend who still holds the old finding secret can run nodes there and learn who else looks. A new finding secret after every removed friend shortens that window, but does not close it, and neither does padding. A proxy is the answer here too.

What this does not stop: a state that blocks or throttles UDP, blocks whole IP ranges, or whitelists what may pass. The proxy path is the answer to those, and it is only as good as the proxy. Burrow tries not to stand out; it does not promise to get through.

## Groups, messages and posts

Groups are in scope: friends circles, group messages and group posts.

- **Direct messages**: sealed and signed end to end. Small ones can also wait in the mailbox, bigger ones are seeded (below). A message's key is wrapped to each recipient device's long-lived X-Wing key, so it can wait for a device that is offline; the price is no forward secrecy for stored messages: whoever later takes a device's keys can open every message wrapped to it that they recorded, until the device is removed and its keys are gone. Live sessions use fresh keys each time and do not have this weakness.
- **Attachments, in direct messages and groups**: any type (photos, video, voice messages, files). Each is encrypted with its own key and sent as a content-addressed blob ([iroh-blobs](https://github.com/n0-computer/iroh-blobs), BLAKE3-verified), with a thumbnail or preview, resumable transfer, and the same seeding caps and expiry as posts.
- **Posts ("moments")**: a line of text with pictures or clips, for an audience the author picks (some or all friends, or a group), with comments and likes, expiring after 30 days. To friends they travel as signed notes in items, like direct messages, and readers see only the reactions of people they know, so nobody learns the audience or the author's other friends; in a group, every member sees all of it (see groups.md, Moments).
- **Seeding**: items are encrypted for their audience and seeded by the author's devices and by friends. Nobody seeds for strangers. No split by size: a per-friend cap and expiry are the only limits, and both are data the app sets.

**Seeding in 0.3.** When a direct message has not reached every device of the friend it is for within three seconds, the sender hands the sealed item, with the hashes and sizes of its attachments, to up to three friends it is connected to at that moment. Each holder keeps it under its own caps and expiry (at most 14 days), fetches the attachments, and cannot read any of it. The item is filed under a lookup tag only the sender and the recipient can compute, `derive(suite, "seed tag", [their pair secret, day])`. When the recipient next meets a friend, it asks for the tags of every friendship for the days since it last asked that friend, and gets whatever that friend holds; attachments then come from the sender or from any friend who has them. So the holders that help are the friends both have in common. Holders keep an item until it expires, or until the sender, once every device of the recipient has it, sends them a drop notice over their own session; they do not drop it on the first hand-out, since the recipient may have several devices.

What a holder sees: that some items came from the sender, when, how many and how large; which of them share a lookup tag, that is, went to the same person on the same day; and, once that person asks with a matching tag, who it was. So a holder that is asked learns that the sender wrote to the recipient, with the times, counts and sizes. A friend who is asked also learns roughly how many friends the asker has, from the number of tags it sends, and a holder that does not know the recipient fetches the attachments for nothing. Handing items to at most three friends limits both.

Only friends of both sides hold items. Holders who are not the recipient's friends (friends of the sender who do not know the recipient, or friends of friends, with a voucher to find them) are not planned: they would learn the recipient's IP address and make every node a service to strangers, for little gain over mutual friends.

### Group encryption

Burrow takes [p2panda](https://github.com/p2panda/p2panda)'s group encryption rather than writing its own: `p2panda-encryption` (key agreement after the DCGKA paper, post-compromise security) and `p2panda-auth` (membership and roles as an eventually consistent CRDT), MIT/Apache-2.0, carried as vendored copies under `vendor/`, each with its licence and an `UPSTREAM.md` listing every change against 0.8.2. `p2panda-spaces` is not vendored: it is tied to p2panda's Ed25519 operation headers, so `src/groups/` follows its design on Burrow's own identities. How groups work: [groups.md](groups.md).

The change to the crypto crate is the primitives: X25519 and HPKE become X-Wing, XEdDSA becomes the hybrid signature, X3DH becomes the SC-AKE of Hashimoto et al., and a device's group identity is its own device keys, which its signed list certifies. Its DCGKA logic and its tests stay as they are. Groups use its data scheme only, for chats and posts alike: one shared secret per epoch, new on every removal and at least daily, dropped after 30 days. The message scheme's per-message forward secrecy needs every member's messages in order and acknowledged by all; the data scheme lets any entry open whenever its secret arrives, from any member, in any order, which is what devices that are often offline need. The swap gets its own review round before groups ship.

**Threat model.** Members are trusted with what they can read while they are members. A removed member, or a device taken over and then cleaned up, stops reading new messages after the next update (post-compromise security). A key stolen today does not open old messages (forward secrecy in the message ratchet). Relays, seeders and friends of friends see only ciphertext, sizes and timing. Membership changes made at the same time on two devices converge to the same group. Out of scope: a member who copies what they can read, traffic analysis by a global observer, and a device compromised while it is a member.

**Why not MLS.** MLS (RFC 9420) needs its commits applied in one agreed order, which in practice means a delivery service that orders them. Burrow has no server and members are often offline, so commits would fork. DCGKA is built for exactly that: concurrent changes from members who sync whenever they meet.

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
- **Adopt where it is crypto-free or already ours.** iroh stays. `iroh-blobs` for content-addressed seeding (BLAKE3-verified streaming). `p2panda-auth` for group membership: it is generic over the author and operation id types and does no cryptography itself, so its operations are signed with our hybrid signatures.
- **Adapt the group encryption.** `p2panda-encryption` is the design to follow, and its licence lets us carry it. Its primitives are internal, so Burrow vendors it and swaps them for hybrid ones (see "Group encryption").
- **Borrow ideas**: Veilid's numbered crypto kinds (our suites), Holepunch's blind peers (holders seeding what they cannot read), Wesh's multi-device account groups.

## The app layer

Apps build on `Burrow` (`src/app/`), not on the node, because the node leaves a long list of things to do in the right order, and getting one wrong loses friends or makes two keepers.

- **Storage is the app's, the order is ours.** The app implements get, put and delete once; `put` returns when the value is durable and replaces a key in one step. Everything Burrow keeps goes through it under versioned keys (`v1/...`), secrets marked as such so a platform can put them in its keychain. One storage seam instead of a database: a Keychain and a folder are what every platform has, and the CLI's folder is the same thing.
- **Writes settle per key.** A change marks its key; a quarter second later the newest value of every marked key is written once, and a value equal to the last one written is skipped. Where order matters (setup, each step of a device link, an inbox write before its messages are confirmed) the write happens at once and the next step waits for it.
- **Stored, then confirmed, then told.** A reader drains the node's messages into memory as they come, so the network never waits on the app. Batches go to the inbox, then the node confirms them, then the app hears of them. A crash in between means the sender hands them over again, and the inbox drops what it already has by id.
- **Setup is a separate object.** `openBurrow` gives either a ready `Burrow` or a `BurrowSetup`; nothing that needs a person exists before setup, so it cannot be called too early.
- **One call per side for linking**, with the UI as callbacks (show the code, confirm the words); the root and the snapshot are saved at the right steps inside. The new device does not name itself: the keeper does, as the protocol has it.
- **Rooms**: the layer hosts, joins, leaves and re-hosts after a restart, and turns membership into events. Datagrams and streams stay on the room, since a game's traffic owns that channel; a chat line is the app's to define.
- **The inbox** is pages of 64 entries per friend, an index of counts and read marks, and the last 4096 ids per friend to drop repeats. Retention drops whole pages where it can and forgets attachments no kept message names.

## Notifications

No server of ours, and no other app needed where it can be avoided.

- **Known in advance** (an event a friend planned): a local notification each device schedules for itself.
- **Mac**: a small login item keeps the node up in the background and shows native notifications.
- **iPhone, app alive**: the node runs while iOS lets it, and background refresh checks the mailbox when iOS allows.
- **Push providers, built in and pluggable.** A notifier seam in Burrow with three kinds: [ntfy](https://ntfy.sh) (any instance, ntfy.sh by default), [Gotify](https://gotify.net), and a generic UnifiedPush or webhook endpoint. The apps subscribe to the chosen instance themselves (SSE or WebSocket), so on the Mac and while the iPhone app is alive nothing else is installed.
- **Senders post only a wake-up** with no names or content ("A friend is inviting you to play"). The tap opens the app, which fetches the real message over Burrow.
- **A closed iPhone app** can only be woken through APNs with the app's own key. For that case the settings offer "also notify through the ntfy app". A self-hosted ntfy needs `upstream-base-url` set to ntfy.sh for instant delivery on iOS, and the app's help says so.
- **Topics are random secrets**, one per device, and can be rotated by setting new targets.
- **In 0.3**: each device tells its friends and its own other devices its push targets over their sessions. A friend or own device whose message waits for a device it cannot reach posts a fixed wake-up to them, at most once per device every ten minutes, and the woken app calls `catchUp()`. Because a friend chooses the address another device will post to, the node posts only to public https addresses (no private, loopback, link-local, shared, benchmarking, reserved, multicast or NAT64 and 6to4 addresses, no `localhost` or `.local` names, no credentials in the URL). It resolves the name itself, drops every address that is not public and connects only to what is left, so a name that resolves to a private address, now or on a later lookup, reaches nothing. It goes through the node's proxy when one is set (see Under a censoring network) and otherwise through none, follows no redirects, sends nothing but the fixed text, and gives up after ten seconds. A push service learns when a device is woken and from which IPs, not by whom or why. A push target is a capability: every friend told it can post to it directly, not only through Burrow.

## Order

1. 0.1: the library as NX2Apple Online ships it, in its own repository.
2. 0.2: people and devices, the post-quantum handshake, suites and capabilities, pointer records, a plain room API.
3. 0.3: direct messages with attachments, seeding, notifications.
4. 0.4: groups (vendored p2panda encryption with hybrid primitives) and posts.
5. Under a censoring network: the system proxy, relays on 443, blinded DHT keys, Nostr relays as the discovery fallback (see that section).
6. Then: block, mute and privacy settings such as per-friend presence visibility (see Spam below); LAN discovery through iroh's local discovery; friends passing each other the addresses they know.

Not in the core: voice in rooms, public lobbies, and holders who are not the recipient's friends are dropped. Game nights and quick screenshot sharing are for apps to build on groups and attachments.

## Spam

Burrow has no network-wide bans and ships no default block lists: there is no one to run them, and whoever did would decide who may speak. Spam is kept out where it gets in:

- **Invites.** An invite can be revoked, made single-use or good for a set number of uses, and requests through one invite are rate-limited (ten per ten minutes on each device). An invite with uses counts the people who asked through it, not the requests, and the count is the union of what each of the person's devices saw, so it holds across devices; a revocation is kept until the invite would have expired, so a device that has not heard of it cannot bring it back. A used-up or revoked invite is no longer published or let in.
- **Groups.** Admins remove members, and adding members is a permission of its own, so a group decides who may bring people in.
- **A block list per person.** Blocking a person id ends a friendship with them, closes their open request and their sessions, and refuses their sessions, requests and group items from then on. Muting keeps a person's messages but marks them, so the app does not notify. Both are kept with the person's own state, stamped, and synced across their devices with the newest change winning, so a block or an unblock holds everywhere.
- **Later, opt-in:** following a friend's block list, for people who want to share the work.

