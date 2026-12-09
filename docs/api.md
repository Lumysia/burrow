# BurrowKit API

Swift sees what UniFFI generates from `src/ffi/`; signatures, records and enums are there. This page holds only what a signature does not say. It describes `main`; [CHANGELOG.md](../CHANGELOG.md) says what changed.

| Where | What |
| --- | --- |
| `src/ffi/app.rs` | `openBurrow`, `BurrowSetup`, `Burrow` (the app layer; what apps use) |
| `src/app/` | its logic: `storage.rs` (`BurrowStorage`, keys), `events.rs` (`BurrowEvent`), `inbox.rs`, `groups.rs`, `moments.rs`, `profiles.rs`, `devices.rs`, `rooms.rs` |
| `src/ffi/node.rs`, `link.rs`, `mod.rs` | `BurrowNode`, device linking, `BurrowIdentity` / `BurrowDevice` / `BurrowDeviceList` (underneath; apps on `Burrow` don't need them) |
| `src/ffi/room.rs` | `BurrowRoom`, `BurrowStream` |
| `apple/` | `AppleStorage` and the Swift package |

## Starting

```swift
let storage = try AppleStorage()                      // Keychain for secrets, Application Support for the rest
let config = BurrowConfig(scheme: "myapp", data: attachmentsFolder.path)
switch try await openBurrow(storage: storage, events: myEvents, config: config) {
case .ready(let burrow): show(burrow)
case .needsSetup(let setup):
    // new person:          let done = try await setup.create(label: "iPhone"); show done.recoveryPhrase once
    // has another device:  try await setup.linkThisDevice(ui: linkScreen)
    // no device left:      let done = try await setup.recover(phrase: words, label: "iPhone")
}
```

Calls that need a person exist only on `Burrow`, so nothing is sent before setup. One `Burrow` per process; `close()` saves what is pending and throws if that failed. Everything else (which secret goes where, saving, confirming stored messages, link order, recovery keys, profiles and pictures, re-hosting a room after a restart) happens inside.

## Contracts

| Topic | Contract |
| --- | --- |
| Threads | Every `async` call runs on Burrow's own tokio runtime, safe to await from the main actor. Storage and event callbacks come on Burrow threads, never main |
| Errors | `BurrowError.key` for something that is not a key, phrase or list; `.inner` for everything else |
| Ids | A person's id is lower-case base32; a device's endpoint id z-base-32. Group conversations are `group-<id>` and are read with `messages(person:)` |
| Storage | `put` returns only once durable and replaces a key in one step. `kind` is `.secret` (the device secret, the root) or `.state`. Keys are ASCII, `/`-separated, versioned by the first part (`v1/...`). `clear()` deletes every `v1/` key and secret. Burrow writes a key at most every 250 ms, skips unchanged values, and writes at once where order matters (setup, linking, a message before it is confirmed) |
| `AppleStorage` | Secrets in the Keychain (this device only, never synced, after first unlock); the rest as files in Application Support (0700/0600), excluded from backups, since state restored without this device's secret cannot start. A Mac app without a stable signing identity passes `secrets: .files` (0600 files, readable by the same user, like an SSH key); use `.keychain` everywhere else, always on iOS |
| Events | One thread, in order; hop to the main actor yourself. A message is stored before its event, and the sender learns it was delivered only after that, so a crash in between loses nothing. Events queue without bound, so a slow app never slows the network |
| Event meanings | `.message` also fires for this person's own messages sent from another device (`entry.mine`). `.profile` with this person's own id: set on another of their devices; it also fires when a picture arrives (`picture(hash:)`). `.notKept`: an attachment `prefetch` should have kept could not be fetched. `.syncing`: an own device's history was compared; `messages` is how many more it holds in the conversations that differ (0 when in step), each arriving batch is a `.history`. `.trouble`: something could not be saved; Burrow keeps retrying. `FriendInfo.presence` is the highest of what their connected devices last said |
| `BurrowConfig` | `data` nil keeps attachments in memory. `keepDays` / `keepPerConversation` are inbox retention, nil keeps everything. `prefetch` fetches attachments up to that many bytes on arrival, 0 for none |
| Paging | `messages` and `moments` are newest first; pass the last `seq` (moments: `sent`) as `before` |
| Saved messages | A conversation with yourself: its id is your own person id (`me().person`); `send`, attachments, `editMessage`, `deleteForEveryone` and `deleteForMe` work as in any chat. Entries are all `mine` (unread stays 0, no notifications) and never get `delivered` or `held`. They are sealed to your own devices only and reach them live, from the queue when they next meet, and through friends who hold them for a device that is away. BurrowModel: `savedMessages` (the id) and `isSavedMessages(_:)` |
| Delivery | `send` returns the `mine` entry with `delivered` false until a device of the friend takes it (`.delivered`); entries from others have `delivered` true. `held` turns true (`.held`) once something other than the sender keeps it for the friend: a common friend, another own device or a mailbox; show a clock while neither is true, held while `held`, a tick once `delivered`. Both marks reach every own device, also one that was away, newest 256 per device |
| Network check | `diagnose()` says which proxy is in use (`proxy`, e.g. `system (http://127.0.0.1:1080)`, never its password), probes each relay (HTTPS `/ping`), shows the home relay's state, each board (Mainline DHT nodes known, each Nostr relay's websocket, each pkarr relay's answer to a lookup), so `boards` says which path answers, this device's addresses, for every friend and own device whether it is connected and over which relay or directly, with round-trip time, and in `mail` a login to this device's IMAP and SMTP servers. Takes up to 8 s, and up to 8 s more for each email login. Meant for a support screen people can copy from |
| Errors | `BurrowError.Network` means the network let the call down: a device, relay or mailbox did not answer, a connection broke, or no board took a record; trying again later can work. `.Key` is a malformed key or id; `.Inner` is everything else (refused, not allowed, bad input, storage). Match the case, never the message text, which may change |
| Relays and boards | `defaultRelays()`, `defaultBoards()` and `defaultPkarrRelays()` list the built-in relay, Nostr and pkarr relay URLs. `setNetwork(relays:nostr:pkarr:)` replaces all three on a running Burrow at once (an empty relay list turns relays off; behind a forced proxy at least one relay must stay); the app saves the lists and passes them as `BurrowNetwork` on the next start. `probeRelay(url:)`, `probeBoard(url:)` and `probePkarrRelay(url:)` check one URL through the node's proxy and return a `Probe` (`reached`, `ms`, `note`), also for URLs not in use. Any one board is enough for every feature: with a forced proxy the DHT is off, and Nostr and pkarr relays carry the records |
| Mailboxes | Off unless chosen, on both sides. A device that volunteers calls `volunteerMailbox(limits:)` (`defaultMailboxLimits()`: 256 MiB in all, 8 MiB per sender, 64 KiB per item, 14 days; bigger items are refused) and gets a link to give people; `volunteerLink()`, `volunteering()`, `stopVolunteering()`. A person adds a mailbox with `addMailbox(link:)` (`mailboxes()`, `removeMailbox(link:)`); it is shared with their friends automatically, and messages that cannot reach them are left there and fetched on `catchUp()`. Each device adds its own |
| Email | On by default, per device. On first start the device makes an address on a chatmail relay from `mailSettings().relays` (`BurrowNetwork.mailRelays`: nil is Burrow's list `defaultMailRelays()`, `[]` none), or uses the account in `mailSettings().account`; friends and own devices learn it inside the circle and mail what waits for this device while it is away. `setMail(_:)` saves on/off, relays and one IMAP/SMTP account in the app's secret storage and restarts the path; `mailSettings()` returns the account with an empty password, and an empty password in `setMail` keeps the saved one for the same address and login. `mailStatus()`: `state` (`.off`, `.starting`, `.ready`, `.failing` with `note`), `address`, when mail last came in (`received`) and went out (`sent`). It never throws or blocks other paths; every change of the status comes as `.mailChanged(status:)` |
| Same on every device | A friend's profile reaches each of their friend's devices (told per device), and every device passes friends' profiles it hears to its own devices. Own profile fields, per-friend notes (`setFriendNote(person:key:value:)`, `FriendInfo.notes`), app settings (`setSetting(key:value:)` / `setting(key:)`; at most 64 keys, 4 KiB each; keys starting `burrow.` are Burrow's) and `readReceipts` are synced across this person's devices, newest change wins; `.synced` fires when another own device changed any of them. When two own devices are never online together, friends they both meet carry the newest own state (up to 7 days) |
| Logs | `setLog(path:filter:)` writes Burrow's log to a file (created with its folder; at 4 MiB it moves to `<path>.1` and starts again, so at most two files); `path: nil` stops logging. `filter` is a tracing filter, `defaultLogFilter()` when nil (`burrow=debug,iroh=info,warn`). One logger per process: throws if another is installed. Logs hold device ids and relay URLs, no message content |
| Extra relays | `BurrowNetwork.extraRelays` adds relays on top of the public ones (a self-hosted `iroh-relay`, `?token=` for one that needs it); `relays` still replaces them |
| Wake-ups | Call `catchUp()` when a push arrives or the app comes to the foreground; it also dials every friend and own device again at once |
| Linking | `BurrowLinkUi`: the new device shows the code and link (QR); both sides ask whether the four words match. The keeper names the new device. `addDevice(asKeeper: true)` returns after the new device took the keeper role and then deletes the root here. After a cut-short handover, `me().keeper` (list names this device) and `me().holdsRoot` say where things stand; `restoreRoot(phrase:)` fixes a keeper that lost its root |
| Keeper-only | `addDevice`, `removeDevice` |
| `renameDevice` | Any of this person's devices names any of them, at once and on all of them (newest wins); a name is a label, never used for trust, and the signed list keeps the name given when linking. 64 bytes |
| Device colors | `setDeviceColor(device:color:)` works the same way (any of this person's devices, at once, newest wins, nil clears); `addDevice(..., color:)` sets the new device's at linking. Any 1 to 32-byte string, Burrow does not read it; `DeviceInfo.color` |
| Friendship | `request` and `accept` throw until `setProfile` has given a name; `accept` also sends the profile. `renameFriend` is local to this person's devices, never sent. A used-up or revoked invite stops working on all of this person's devices; `days` nil and `uses` nil mean the maximum and any number |
| Friend code | `Me`/`FriendInfo.friendCode` and `personFriendCode(id:)` give 16 characters, `XXXX-XXXX-XXXX-XXXX`. `findByCode(code:)` returns `CodeMatch { person, name, fields, invite }` once it has reached the device that published the code; show the name and what the app draws from the fields, and on confirm call `request(invite: match.invite)`. It throws for a malformed or own code, an existing friend, or no one found. A person is findable by code once `setProfile` has given a name |
| Profile | `setProfile(name:fields:)` sets the name and the app's own fields (`<app>.<name>` keys, at most 32, 1 KiB in all; Burrow does not read them), `setPicture(bytes:)` a picture of at most 64 KiB or none. `setProfile` goes to this person's other devices (picture included) and to friends now and whenever next reached; pictures are asked for and answered inside |
| Versions | `FriendInfo.compat` and `DeviceInfo.compat` say whether that friend's or own device's app speaks this one's wire version (`.compatible`), is older (`.theyNeedUpdate`) or newer (`.weNeedUpdate`); nil until a device was met since start. A friend counts as compatible when any of their devices is. `Room.join` throws `BurrowError.TheyNeedUpdate` or `.WeNeedUpdate` for a host on another version, and a host turns such guests away. Show who needs to update instead of a join that cannot work |
| Presence | A friend or own device that is connected and said nothing counts as `.online`; one not connected is `.offline` (within a minute of it stopping or vanishing; a running device is dialled again within 3 minutes of a dropped link, at once on start and on `catchUp`); `FriendInfo.lastSeen` is when any of their devices was last connected to this one (now while connected, 0 if never); a friend is shown at their most active connected device. `setPresence(_:friends:)` goes to this person's other devices as given and to friends as `friends` (nil: the same), now and to each that connects later; `.offline` for friends hides this person from them. `.active(activity:room:)` carries what the person is doing as the app's own bytes (Burrow never reads them) and, optionally, a room; with the room at most 1 KiB, or `setPresence` throws. `devices()[].presence` is what each device last said while connected (`.offline` otherwise; this device's own value for `this`); changes come as `.presence` with this person as `person`. A device that drops without saying so shows `.offline` on the next read, with no event. `lastSeen`: unix seconds this device was last connected to that one (now while connected, 0 if never), kept across restarts |
| Block / mute | Block ends the friendship and refuses everything; mute keeps messages but events carry `muted: true`. Both sync across this person's devices |
| Profiles | Several people in one app: one `Burrow` open at a time, each with its own `AppleStorage(service:folder:)` (the service keeps Keychain items and the folder apart) and its own `config.data`. `close()` stops everything that Burrow runs for it (background work, boards, proxy bridges, sockets) even while the app still holds the object; close public rooms and watches first, they are separate. Then open the next |
| `forgetThisDevice` | Deletes everything (`storage.clear()` and attachments under `config.data`). Throws on the keeper while other devices are listed; others stay listed until the keeper removes them |
| Read state | `markRead` moves this person's read position on all their devices (newest wins; `.read(person:reader:upTo:)` with `reader` = this person). With `readReceipts` on (the default), the friend or each group member also learns it: `Conversation.readBy` holds each reader's position as a `seq` in this conversation (`.read` again when it moves), so an own message is read by those whose `upTo` is at or past its `seq`. Off is reciprocal: none sent, none shown. A receipt goes about a second after reading stops and only when the position advanced; one for a message not here yet shows once it arrives |
| Changing messages | `editMessage` and `deleteForEveryone` work on this person's own messages only, with no time limit; they reach every member like a message, also ones away (`.edited(person:entry:)`, `.retracted(person:id:)`; the entry keeps its place with `edited` set, or `retracted` with no text or attachments). These are signed requests that honest apps follow: anyone who already got the message may have kept a copy, and a modified app can ignore them. `deleteForMe` and `clearConversation` remove messages on all of this person's devices (another device learns it when they meet and sends `.history(person:added:)` with `added` 0); a message deleted this way never comes back here, a cleared conversation takes new messages. None of this throws for a message another device has not received yet |
| Conversations on every device | A message this person sends reaches their other devices, also ones away at the time (the friend passes it on). Devices of one person fill in each other's conversations, groups included, when they meet; entries come in sent order, as read, and `.history(person:added:)` says to reload that conversation (its `seq` numbers changed). Attachments come as references, fetched on demand |
| `forgetConversation` | Also drops attachments nothing else names (another conversation, group message or moment) |
| Groups | `createGroup` throws, naming whose keys are missing, until each friend's devices have shared group keys with this one (they do when they meet). Admins add with any role, remove and change roles; inviters add friends as readers or members. Members need not be friends of each other. `.groupSeatEmptied`: two different rollovers from one person's old identity arrived, so their seat was emptied; an admin adds the right person again ([design.md](design.md#groups)) |
| Moments | Kept 30 days. Friends' comments and likes go to the author, who passes them on; each reader sees those of people they know. Only the author deletes. `.moment` carries the whole `MomentInfo` again on each change |
| Rooms | One at a time. A hosted room reopens by itself after a restart (`.roomOpenedAgain`). Membership comes as `Burrow` events; use the room's datagrams and streams for data, not its `nextEvent()`. `paths()` reads the connection's own measurements, no extra traffic: the host gets one per guest, a guest one for the host (everything goes through the host). `relay` is the relay's host name; a session appears once it has a measured path. `say(text:)` (512 bytes) reaches everyone, the sender too, as `.said` in the host's order; a joiner first gets the last 20 lines; nothing is stored; `ignore` hides a slot's lines. `members()[].link` is the host's measured path to that member, on every member's device (nil for the host and until measured); the host sends it every 3 s when a value moved by more than 5 ms and a fifth, or the path changed |
| Public rooms | For strangers; ask the person first, their privacy drops for that room. `publicWatch(topic:)` streams `.listed` (new or changed) and `.gone` for one topic; put the app's compatibility in the topic. `publicHost(topics:)` lists one room under 1 to 8 topics at once (duplicates count once), on every board, and keeps them all refreshed and withdraws them together; it throws unless every topic is listed on at least one board at the start. It lists until the room is closed and updates free places itself; `setPayload` changes the listing. `publicJoin(listing:)`. Each runs on its own throwaway identity, relay only: never the app's room, not reopened after a restart, membership from the room's `nextEvent()`. Host: `kick(slot)` (that device stays out). Anyone: `ignore(slot:ignored:)`. Needs relays, and the DHT or Nostr relays, else throws |
| Attachments | An empty `mime` (or `application/octet-stream`) is guessed from the first bytes, then the name |
| `fetch` | `person` is who wrote it (`entry.author`, a moment's `owner`) |

## Limits

| Limit | Value | Source |
| --- | --- | --- |
| Direct message text / attachments | 16 KiB / 16 | `node/direct.rs`, `attachments.rs` |
| Letter (`post`) | 240 bytes | `records.rs` |
| Profile picture | `maxPicture()` (64 KiB) | `messages.rs` |
| Invite life | at most 7 days; requests through one invite: 10 per 10 minutes | `circle/mod.rs`, `node/spam.rs` |
| Email | 1 MiB of items per mail; taken in: 2 MiB per mail, 64 MiB a day, 8 MiB a day per sending address; sent: 64 MiB a day | `mail/mod.rs` |
| Push targets | 4; a device sends at most one wake-up per device per 10 minutes, content only "Something new in Burrow" | `push.rs` |
| Attachment storage | default 2 GiB, 0 = no limit; in-memory fetch up to 64 MiB | `node/blobs.rs` |
| Seeding for friends | default 256 MiB per friend, 7 days; life at most 14 days | `seeds.rs` |
| Node message buffer | 64 (while full, sessions stop reading peers) | `node/mod.rs` |
| Room datagram | 64 KiB; a member's place is kept 60 s; `join` gives up after 30 s | `room/mod.rs` |
| Public room | 2 to 64 places, host included; payload 1 KiB (about 750 bytes to be listed on the DHT too); a listing lasts 10 minutes after its last refresh (every 4 minutes); a watch keeps 200 | `lobby/` |
| Link offer | ends after 10 minutes if nobody met it | `link.rs` |
| Recovery | friends find a recovered person for 30 days | `circle/recovery.rs` |

Push URLs must be public https. Anyone told a target can post to it, so a topic URL is a capability.

Storage cap eviction: what is held for friends goes first, then fetched attachments oldest first; this person's own stay until forgotten. Fetches the node starts by itself make room first (at most four at once) and skip anything bigger than the cap; fetches on request make room after.

## Underneath: the node

Only for what `Burrow` does not cover (`burrow.node()`), or an app built directly on it.

| Topic | Contract |
| --- | --- |
| Identity | The root lives only in the recovery phrase and on the keeper (the first device unless moved); other devices keep their device secret and the list. A 0.1 player's secret is a root. The phrase is 24 words, case and spacing ignored. `friendCode` (twelve digits) is for recognising someone, not proof |
| `start` | First time: `list` is this device's list (nil while waiting to be linked), `saved` nil. After: `list` nil, `saved` from the last `saved()`/`nextSaved()`. Throws on saved bytes that do not read: never start such a device empty, its next save would replace what was there |
| `BurrowNetwork` | `relays`: nil for n0's public relays, URLs (a `?token=` is sent as that relay's access token, [relays.md](relays.md)), empty for direct only. `proxy`: nil or `"auto"` uses the system proxy, if any, for relay, Nostr and push connections and keeps direct paths; `"none"`; `"system"` or `http://` / `socks5://` / `socks5h://` (names always resolved by the proxy) send everything through it: every connection is relayed over TCP and the DHT is off, so that with no relays throws. With nil or `"auto"` relay connections always go through Burrow's loopback bridge, which follows the system proxy as it changes (checked every 30 seconds and on `catchUp()`): open tunnels end on a change and reconnect the new way; a chosen proxy is read when the device starts. `nostr`: nil for defaults, `wss://` URLs, empty for none. `pkarr`: nil for defaults, `https://` pkarr relay URLs, empty for none; always reached through Burrow's loopback bridge, so through the proxy when there is one. `lan` (default true): mDNS under daily tags only friends can compute |
| Saving | Save every `nextSaved()` at once, replacing the last in one step, protected like the device secret: a device restarted from an older save may be one its friends have moved past |
| `nextMessage` | Read it continuously in its own task (64-message buffer above) |
| `confirm(ids:)` | Call after storing `.direct` messages and letters; only then does the sender count them delivered. Until then they come again each run and after restarts, so keep by id. Each device confirms for itself |
| Letters | `post` returns once kept and throws only for non-friends or length, so calling again sends a second letter. `collect()` shows DHT letters not shown before; a letter is read, and dropped by the friend, only once confirmed |
| Friendship | `request`, `accept`, `decline`, `remove` succeed while the other side is away and are delivered when a device is reachable; requests and answers survive restarts and work on any of the person's devices |
| Device list | `setList` only on the keeper, throws for a list without this device (hand the role over first) and unless it follows the newest list: rebuild from `ownList()`. Show device management only when `isKeeper()`. A device off the newest list is refused; its sends throw |
| `holdRecoveryKey` | Call at every start on the device holding the root |
| Recovery | `recoverTo(fresh:...)` gives saved state for a fresh identity rolled over from the old one; show `fresh`'s phrase, keep its root. Old friends get `.request` under their old name: show it, since anyone who had the old recovery key, ex-friends included, can ask |
| Attachments | `fetchAttachmentTo` (app: `fetch(person:attachment:path:progress:)`) resumes: what arrived stays held, also across restarts, and calling it again fetches only the rest; progress counts from what is already here. Partial data counts toward the storage cap. `forgetAttachment` once nothing the app keeps names it; space returns at the next sweep |
| Pictures | Keep one only when `hashPicture(bytes:)` equals its hash and it fits `maxPicture()`; cache by hash |

Linking on the node (`link.rs`), in order:

| New device | Keeper |
| --- | --- |
| `start(list: nil)`, `offerLink` -> code/link, `meet()` -> words | `linkDevice(codeOrLink:)` -> words; one link at a time, free again once `confirm` returns |
| after the person confirms: `joined(node:)` -> `list`, `saved`, `keeper`; save `saved`, then `done()` (without it the keeper drops the device again) | `confirm(...)` waits for both confirmations, returns after `done()`; if it throws, link anew |
| if `keeper`: `takeKeeper()` -> identity with root; save root, then `taken(node:)`; not keeper until then | with `makeKeeper`, returns after `taken`; then delete the root here. If it throws, keep the root (`isKeeper()` tells) |

Once a keeper has met an offer, no other is let in. `stopLinking()` stops waiting.

Rooms: the host is slot 0, `roomEveryone()` all. Guests prove the secret, and `join` returns only once the host proved it too. `hostAgain(members:)` gives guests their old slot back for a minute; keep the secret and `members()` while hosting. `roomSecret` is slow on purpose; `newRoomSecret` is for a secret shared by link. The host sees the room's traffic.

An always-on device (home server, VPS) runs the `burrow` program: [always-on.md](always-on.md), [cli.md](cli.md).
