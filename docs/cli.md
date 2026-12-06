# The `burrow` command

`burrow` is a Burrow device on the command line, for desktops and servers and for trying Burrow by hand. One folder is one device of one person. A long-running `burrow run <folder>` keeps the device online; every other command is a short request to it, made through a socket in the folder (`socket`, readable by the folder's owner only). Answers are one JSON object per line on standard output; errors go to standard error with exit code 1.

By default a device uses what the apps use: the public Mainline DHT to find people and n0's public relays when a direct connection is not possible. `--relay <url>` (repeatable) uses other relays (a `?token=` in the URL is the relay's access token; running one: [relays.md](relays.md)), `--relay none` direct connections only, and `--no-dht` keeps off the DHT. `--proxy <url>|system` sends everything through an `http://`, `socks5://` or `socks5h://` proxy, or the one the environment names (`ALL_PROXY`, `HTTPS_PROXY`, `HTTP_PROXY`); behind a proxy every connection goes through a relay and the DHT is off. Without the DHT, devices only find each other when they already know an address, so `--no-dht` is for tests and closed setups; no command takes an address.

Build it with `cargo build --release --bin burrow`; the binary is `target/release/burrow`.

## What is in a folder

| File | What |
| --- | --- |
| `device` | This device's secret keys. Never copy it to another machine |
| `root` | The person's root, only on the keeper device. Whoever has it can speak for the person |
| `state` | The person's device lists, friends and keys, written in one step after every change |
| `blobs/` | Attachments |
| `socket` | Where `run` listens while it runs |

The folder is created with mode 0700. If `state` does not read, `run` refuses to start rather than overwrite it.

## Starting a device

```
burrow init <folder> [--label <name>] [--no-root]
```

Makes a new person with this device as its only device and prints the person id and the 24-word recovery phrase. Without `--no-root` the folder keeps the root, so this device is the keeper (it can add, rename and remove devices); a line says so, because anyone who copies the folder can then speak for the person. With `--no-root` the root exists only in the printed phrase: write it down, because this device cannot change the device list and nothing else can recover the person.

```
burrow recover <folder> [--label <name>]
```

For when no device of the person is left: while one is, link a new device from it instead (`burrow link`, with `--keeper` on its side if the keeper is gone). Asks for the recovery phrase on standard input and needs an empty folder. It makes a fresh identity rolled over from the old one, with a list naming only this device as keeper, and prints the new recovery phrase to write down: the old phrase now speaks only for the old identity. While `run` runs, friends who cannot reach the old devices find this device for the next 30 days, follow the rollover and ask to be friends again; their requests show in `burrow requests` under the name they used with you, and `accept` brings them back. An ex-friend who still has the old recovery key can ask too, so check the name before accepting. On a folder whose device list names this device as keeper but whose root is missing (a handover cut short), `recover` with the person's phrase only puts the root back.

```
burrow link <folder>
```

Makes this folder a device of a person who already exists. It prints a short code and a link; type the code or give the link to the person's keeper (`burrow device <keeper folder> link <code or link>`). Both sides then print four words; type `yes` here if they match. The keeper sends the person's friends, keys and the rest of their shared state with the device list; `link` checks it all arrived intact and saves it before it finishes. If the keeper hands over the keeper role (`--keeper` on its side), this folder then saves the root, takes the list that names it as keeper, and says so; if that last step fails, this folder holds the root but is not the keeper, and the old keeper stays it.

```
burrow run <folder> [--auto-confirm] [--storage <bytes>] [--relay <url>|none]... [--proxy <url>|system] [--no-dht]
```

Keeps the device online until Ctrl-C, SIGTERM or `burrow stop <folder>`. It prints `Running as <person> (this device <device id>)`, with the device id in the same form every other command uses; `status` shows its current address. A second `run` on the same folder refuses: `burrow is already running on <folder>`. It keeps catching up with friends and the person's other devices, delivers what they could not, and holds items for friends. `--storage` caps the attachments kept (2 GiB by default, 0 for no limit). `--auto-confirm` confirms every direct message as soon as it is saved and fetches its attachments; use it on a server that only relays. Without it, direct messages stay pending until `burrow confirm`, and their senders keep them until then (see Messages).

Only one `run` per folder: a second one refuses to start.

## The person's devices

```
burrow devices <folder>
```

`{"version":N,"devices":[{"device":"<id>","label":"...","this":true|false}]}`.

The rest need the keeper: the folder with `root` whose device the device list names as keeper (`status` shows `keeper` and `holds_root`).

```
burrow device <folder> link <code or link> [--label <name>] [--keeper]
```

Finds a device waiting in `burrow link` (one at a time) and hands it the next device list once the person has typed `yes` on the new device after comparing the four words (they are in this command's answer and on the new device's screen; running this command is the keeper's side of the confirmation). Answers `{"words":[...],"version":N,"keeper_moved":false}` once the new device has saved the person's state and says it is ready; if it never says so, the command fails and the device is taken off the list again. With `--keeper` this device then signs a list naming the new device as keeper and sends it with the root; the answer comes once the new device has saved the root and taken that list, and then this folder's `root` is deleted. If the new device does not confirm, the command fails and this folder keeps its root and stays the keeper, unless the list naming the new device reaches it later; `status` tells which.

```
burrow device <folder> remove <device>
burrow device <folder> rename <device> <label>
```

Signs the next list without that device, or with the new label; either refuses a device that is not one of the person's. The keeper cannot remove itself: hand the role to another device first (`link --keeper`). Removing a device gives every friend new keys at once. The removed device learns it the next time it meets one of its siblings; its `status` then shows `"removed":true`, and its sends fail with "this device was removed from its person's device list".

## Friends

```
burrow invite <folder>
```

`{"invite":"burrow://friend/..."}`: a link that works for seven days. Whoever has it can find this person's devices and ask to be friends.

```
burrow request <folder> <invite> --name <name they see>
```

Asks the person the invite names. `{"asked":"<person>"}`. Fails if the invite is wrong or expired, or if this device has not finished joining its person yet.

```
burrow requests <folder>
burrow accept <folder> <person> --name <name they see>
burrow decline <folder> <person>
burrow remove <folder> <person>
```

`requests` lists open requests from people who are not friends yet, as `{"from","name"}`. They are kept on disk and shared with the person's other devices, so they survive a restart and any device can answer them; an answered or declined request leaves the list on every device. `request` refuses someone who is already a friend, and one's own invite. `remove` ends a friendship at once and succeeds even when they are away: they are told the next time one of their devices is reachable.

```
burrow friends <folder>
```

`{"friends":[{"person":"...","name":"...","devices":[...],"keys_ready":true|false}]}`. `keys_ready` is false until both sides' keys for the friendship have arrived; letters wait until then.

## Messages

```
burrow send <folder> <person> [<text...>] [--reply <message id>] [--attach <file>]...
```

A direct message to a friend's devices (and this person's other devices), up to 16 KiB of text and 16 attachments of any size; with `--attach` the text may be left out. Words after `--` are text even if they start with `--`. `{"id":"<message id>"}`. If the friend is away it waits, and within a few seconds is handed to mutual friends who are connected, to hold; keep `run` running for those seconds after sending.

```
burrow inbox <folder> [--follow]
```

Everything this `run` has received, one event per line (the last thousand), then exits. It lives in memory: after a restart only what is still pending (unconfirmed direct messages, letters not yet read) comes again, while open requests stay in `requests`. Each direct message shows once per run; with `--follow` it then keeps printing new events until interrupted. Events:

| `event` | Fields |
| --- | --- |
| `request` | `from`, `device`, `name` |
| `accepted`, `declined`, `removed` | `from` (and `name` for accepted) |
| `direct` | `id`, `with` (the friend), `mine` (sent from another device of this person), `sent`, `text`, `reply_to`, `attachments` (`id`, `name`, `mime`, `size`) |
| `letter` | `from`, `sent`, `text`: letters friends posted, whether they arrived live or were left on the DHT |
| `not_kept` | `id`, `attachment`, `reason`: with `--auto-confirm`, an attachment of that message could not be kept (too large for the storage cap, or nobody had it) |
| `presence`, `profile`, `moved`, `picture` | `from` and what changed |

```
burrow confirm <folder> <message id>...
```

Says these direct messages are kept. Only then does the sender count them as delivered. A direct message that is not confirmed is handed over again whenever the devices meet, so after a restart it shows up in `inbox` again; that is how an app makes sure nothing is lost between arrival and storage. Each device confirms for itself: confirming on one device does not stop the message from coming to the person's other devices.

```
burrow fetch <folder> <person> <attachment id> <file>
```

Fetches an attachment and writes it to the file, replacing a file already there. It asks connected devices first (the sender's, this person's, friends who hold it), then dials the sender's devices; a copy already on this device is used without fetching again. `<person>` is the message's `with`. Decrypting is local work: a debug build manages a few MB/s, a release build much more.

```
burrow post <folder> <person> <text...>
```

A letter is up to 240 bytes, left on the DHT when the friend is away and kept there until they have read it. `post` succeeds once the letter is kept; running it again sends a second letter. `run` picks up the letters friends left and shows them in `inbox` as `letter` events.

## Rooms

```
burrow room <folder> host --secret <words> [--name <name>]
burrow room <folder> join <host device> --secret <words> [--name <name>]
```

A room is a live group around one host: anyone with the same secret joins with the host's device id, friend or not; the host's address is found on the DHT through the secret. `host` answers `{"hosting":"<device>"}`; give that device id and the secret to the others. `join` answers `{"joined":...,"slot":N}`; the host is slot 0. `host` or `join` first leaves the room this device is in. The host keeps the room in the folder: when its `run` restarts it hosts the room again, everyone keeps their slot, and guests come back on their own. `say` to a slot nobody holds, or while the host is away, fails instead of sending into nothing.

```
burrow room <folder> say <text...> [--to <slot>]
burrow room <folder> members
burrow room <folder> events [--follow]
burrow room <folder> leave
```

`say` sends to everyone, or one slot. `events` prints what was said (`{"event":"said","from":slot,"text":...}`) and who came, left or reconnected, as JSON fields: `joined`, `back`, `away`, `left` (`slot`, `name`), `path` (`slot`, `relayed`), `reconnecting` (`reason`), `reconnected` (`after_ms`), `ended` (`reason`). One room at a time per device.

## Other

```
burrow status <folder>
```

While `run` runs: `{"person","device","keeper","holds_root","removed","address","friends","storage_used"}`. `keeper` is whether the device list names this device as keeper; `holds_root` whether this folder has the root (after a cut-short handover both can differ). Otherwise it reads the folder and prints the person, devices and friends as plain text.

```
burrow push <folder> set <target>...
```

Where to wake this device when a message waits for it: `ntfy:<url>`, `webhook:<url>` or `unifiedpush:<url>`. No targets clears them.

```
burrow storage <folder> [--cap <bytes>]
burrow stop <folder>
```

`storage` answers `{"used":N,"cap":N}` in bytes; `--cap` sets the cap first (0 for no limit) and drops what is over it at once. The cap covers attachments fetched from friends and items held for them; attachments this device sent stay until forgotten, so `used` can be above the cap. With `--auto-confirm`, an attachment that does not fit shows as a `not_kept` event. `stop` ends `run`.

Device ids are the 52-character form `status`, `devices` and `friends` show; the 64-character hex form is accepted too.

## Walkthrough: two people from nothing

Each person needs a folder and a terminal running it.

```
burrow init ./alice --label "Alice laptop"      # prints Alice's id and recovery phrase
burrow init ./bob --label "Bob phone"
burrow run ./alice &                            # in its own terminal
burrow run ./bob &
```

Alice invites Bob; Bob asks; Alice accepts:

```
burrow invite ./alice                           # {"invite":"burrow://friend/..."}
burrow request ./bob 'burrow://friend/...' --name Bob
burrow requests ./alice                         # Bob's request, with his person id
burrow accept ./alice <bob's person> --name Alice
burrow friends ./bob                            # Alice, with "keys_ready":true
```

A direct message with a file, read and confirmed:

```
burrow send ./bob <alice's person> 'here is the photo' --attach photo.jpg
burrow inbox ./alice                            # a "direct" event with id and attachments
burrow fetch ./alice <bob's person> <attachment id> got.jpg
burrow confirm ./alice <message id>
```

A letter, and a room:

```
burrow post ./alice <bob's person> 'see you at eight'
burrow room ./alice host --secret 'tea time' --name Alice    # {"hosting":"<alice's device>"}
burrow room ./bob join <alice's device> --secret 'tea time' --name Bob
burrow room ./bob say hello
burrow room ./alice events
```

A second device for Alice, then the keeper role moved to it:

```
burrow link ./alice-desktop                     # prints a code and a link; leave it waiting
burrow device ./alice link <code or link> --label "Alice desktop"
                                                # both print four words; type yes in the link terminal
burrow device ./alice link <code of a third device> --label "Alice new phone" --keeper
                                                # afterwards ./alice has no root; the new device is the keeper
```

The first `request` can fail for a few seconds after `run` starts, while the address record reaches the DHT; try again.
