# The `burrow` command

A Burrow device on the command line, for desktops, servers and trying Burrow by hand. Commands and flags: [usage.txt](../src/bin/burrow/usage.txt) (`burrow help`); output shapes: `src/bin/burrow/act.rs`, `inbox.rs`, `groups.rs`. Build with `cargo build --release --bin burrow`. An always-on device: [always-on.md](always-on.md).

## How it runs

One folder is one device of one person. `burrow run <folder>` keeps it online until Ctrl-C, SIGTERM or `burrow stop`; every other command is a request to it over `<folder>/socket` (owner-only). A second `run` on a folder refuses. Answers are one JSON object per line on stdout; errors go to stderr with exit code 1. Without `run`, `status` reads the folder and prints plain text.

| In the folder | What |
| --- | --- |
| `v1/device` | This device's secret keys. Never copy to another machine |
| `v1/root` | The person's root, only on the keeper. Whoever has it speaks for the person |
| `v1/state` | Device lists, friends, keys |
| `v1/inbox/`, `v1/profiles`, `v1/pictures/`, `v1/room` | Inbox per friend, profiles and pictures, the hosted room (reopened on restart) |
| `blobs/` | Attachments |
| `socket` | Where `run` listens |

The `v1/` files are the app layer's storage (`FolderStorage`, `src/app/storage.rs`), with the same rules as [api.md](api.md) ("Contracts"). The folder is 0700. If `v1/state` does not read, or exists without `v1/device`, `run` refuses rather than overwrite it.

`run` stores each direct message and letter in the inbox before confirming it, so the sender counts it delivered once it is on disk. It retries owed answers every minute and collects letters at start and every 15 minutes. `--prefetch` fetches every attachment on arrival (for an always-on device); `--keep-days` drops older messages and the attachments only they named; `--storage` caps attachments (2 GiB default, 0 none).

## Network flags (`run`)

| Flag | Effect |
| --- | --- |
| default | Mainline DHT to find people, n0's public relays when direct fails, a few public Nostr relays, LAN discovery |
| `--relay <url>`... / `none` | Other relays (`?token=` is the access token; [relays.md](relays.md)) / direct only |
| `--proxy <url>\|system` | `http://`, `socks5://`, `socks5h://`, or `ALL_PROXY` / `HTTPS_PROXY` / `HTTP_PROXY`. Everything goes through a relay and the DHT is off |
| `--nostr <url>`... / `none` | Nostr relays records also go to / none |
| `--mail <relay>`... / `none` | chatmail relays to make this device's email address on (default: Burrow's list) / none |
| `--pkarr <url>`... / `none` | pkarr relays records also go to / none |
| `--no-dht` | Devices find each other only from known addresses, and no command takes one: for tests and closed setups |
| `--no-lan` | No mDNS finding or announcing |

## What usage.txt doesn't say

| Command | Note |
| --- | --- |
| `init --no-root` | The root exists only in the printed phrase: this device can't change the device list and nothing else can recover the person |
| `recover` | Only when no device of the person is left; otherwise `link` (with `--keeper` on the keeper's side). Reads the phrase on stdin, needs an empty folder, prints a new phrase (the old one now speaks only for the old identity). Old friends ask again within 30 days, under the name they used; an ex-friend with the old recovery key can too, so check names. On a keeper folder missing its root, it only puts the root back |
| `link` / `device link` | Type `yes` on the new device when the four words match; running `device link` is the keeper's confirmation. `device link` prints `{"words",...,"confirm":"on the new device"}` first, then the result once the new device is ready; if it fails the device is dropped from the list. With `--keeper`, the keeper's `v1/root` is deleted after the new device took the role; if that step fails it keeps the root (`status` shows `keeper` and `holds_root`) |
| `device remove` | The keeper can't remove itself. Every friend gets new keys at once; the removed device learns it from a sibling (`"removed":true`, sends fail) |
| `profile --name` | Needed before `request` or `accept` |
| `friends`, `devices` | `keys_ready` is false until both sides' keys arrived; letters wait until then. `online` is reachable now; `presence` is what they set (`"online"`, `"offline"` or `{"doing","room"}` (`doing` is the activity read as text)); `last_seen` is unix seconds (0: never) |
| `presence` | Without a value, shows this device's own. Text other than `online`/`offline` becomes what you are doing; `--friends` is what friends see instead (own devices always see the full one) |
| `send` | Text after `--` is text. An away friend's message is handed to connected mutual friends to hold; keep `run` up a moment after sending |
| `messages` | 50 per page by default |
| `inbox` | Events since `run` started (last thousand), then exits; `--follow` keeps going |
| `fetch` | `<person>` is the message's `with`, or the `author` for group messages (friend or not). Replaces the file; release builds decrypt much faster than debug |
| `group` | Readers can't post. After a removal or leave, the next message uses a secret the removed person never gets |
| `room` | Anyone with the host's device id and secret joins, friend or not. `say` sends a chat line to everyone; `send` a datagram, failing to an empty slot or while the host is away. `events` shows both. One friends' room per device; `host`/`join` leaves the current one |
| `edit`, `unsend`, `delete`, `clear` | `<conversation>` is a person or `group-<group>`; ids are the hex `id` from `messages`. `edit`/`unsend` only for your own messages |
| `lobby` | Public rooms for strangers, on a throwaway identity and relays only (needs relays, and the DHT or Nostr relays). `list` starts watching a topic and shows what is listed so far, so run it again after a few seconds. While a public room is open, `room` commands act on it; `room leave` closes it |
| `storage --cap` | Drops what is over at once; disk space returns within a minute. This device's own sent attachments stay, so `used` can exceed the cap |
| `BURROW_LOG` | Set on `run` for logs on stderr, as a tracing filter: `BURROW_LOG=burrow=debug,iroh=info` shows sessions opened, refused and ended and why |
| `diagnose` | What `diagnose()` returns: relays, boards, addresses, and each friend and own device's path |
| device ids | The 52-character form shown everywhere; 64-character hex also accepted |

## Walkthrough

```
burrow init ./alice --label "Alice laptop"; burrow init ./bob --label "Bob phone"
burrow run ./alice & burrow run ./bob &
burrow profile ./alice --name Alice; burrow profile ./bob --name Bob
burrow invite ./alice                                  # {"invite":"burrow://friend/..."}
burrow request ./bob 'burrow://friend/...'             # may fail for a few seconds after run starts
burrow requests ./alice; burrow accept ./alice <bob>
burrow send ./bob <alice> 'photo' --attach photo.jpg
burrow messages ./alice <bob>; burrow fetch ./alice <bob> <attachment id> got.jpg
burrow link ./alice-desktop                            # waits with a code
burrow device ./alice link <code> --label "Alice desktop"   # type yes in the link terminal
```
