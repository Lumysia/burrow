# Burrow

A friends circle with no servers. Each person is a key made on their own device, with several devices per person, and friends find and reach each other directly: friend requests, presence and profiles, direct messages with attachments, groups, moments and rooms, all end to end encrypted with a post-quantum handshake on every connection. Rust core, Swift bindings for macOS and iOS, and a `burrow` command for desktops and servers.

Burrow started inside [NX2Apple Online](https://github.com/Lumysia/nx2apple-online), where it carries friends and online play. It lives on its own so any app can use it.

**Status:** 0.5, before 1.0. Breaking changes are marked in [CHANGELOG.md](CHANGELOG.md), and every release is a tag.

## What goes through other people's machines

Burrow has no server of its own. Devices find each other through friends, the local network (mDNS under daily tags only friends can compute), the Mainline DHT and public Nostr relays, all at once.

- **Mainline DHT nodes and Nostr relays** (by default nos.lol, relay.primal.net, nostr.mom and offchain.pub) store sealed address records under keys that change daily. They see the IP address that publishes or looks one up, but can't read the records or list who uses Burrow.
- **iroh relays** (n0's public ones by default) carry traffic when two devices can't connect directly. They see device ids, IP addresses and how much is sent, never the content. You can run your own with a token ([docs/relays.md](docs/relays.md)), or use none.
- **Mutual friends** may hold a sealed message until its recipient comes online. They see who wrote to whom and when, not what.

Behind a firewall everything can go through an HTTP or SOCKS5 proxy, or the system's: the DHT and LAN are then off and every connection is relayed over TCP. The details are in [docs/design.md](docs/design.md).

## Docs

- [docs/api.md](docs/api.md): the Swift API. Apps start with `openBurrow`, which gives a ready `Burrow` or a setup step.
- [docs/cli.md](docs/cli.md): the `burrow` command, and [docs/always-on.md](docs/always-on.md) for running it as an always-on device.
- [docs/design.md](docs/design.md), [docs/protocol.md](docs/protocol.md) and [docs/groups.md](docs/groups.md): how it works.

## Build

`cargo test` for the crate and `cargo build --release --bin burrow` for the command. On a Mac, `./apple.sh` builds `apple/BurrowFFI.xcframework` and the Swift package `BurrowKit` in `apple/`.

## Licence

Mozilla Public License 2.0, see [LICENSE](LICENSE). Releases 0.1.0 and 0.1.1 were published under the MIT licence and stay under it; later versions are MPL-2.0.
