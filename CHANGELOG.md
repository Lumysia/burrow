# Changelog

Every release is a git tag. One line per change; **Breaking** says what to do.

## Unreleased

## 0.51.4

- Rooms heal a lost direct path instead of ending: room connections ping every path each second, so the relay path stays open as a backup while a direct path carries the game and takes over at once when the direct path dies; a room connection now ends after 30 s without hearing anything instead of 15; and while a device is reachable only through a relay, a direct path is tried again after 5 s, doubling up to a minute (iroh tried once a minute), and from 5 s again after a network change. No API change.

## 0.51.3

- Room links are logged at debug level, so a dropped room can be read back from both devices: every path change (relay or direct) with its round-trip time, a link that goes quiet for 3 s and how long the gap was when it's heard again, a summary every 30 s, and why the link closed. Peer IP addresses are not logged. No API change.

## 0.51.2

- Fix: joining a friend's room by link could fail with no room found, while the two devices could reach each other, when no board had the room's record for the guest (a host on a network that blocks Nostr and the pkarr relays, a guest whose DHT was down after a network change). `findRoom` now also asks friends and own devices over their open sessions, and the host or any member answers. No API change.

## 0.51.1

- Fix: `devices()` showed another own device as "not seen" or hours old when this device had not been connected to it itself, even if it was online all day. Own devices now share when they last saw each device (live, and through friends for a device that is away), and `lastSeen` is the newest of those. Friends' `lastSeen` gains the same.

## 0.51.0

- **Breaking** (BurrowModel): one avatar for every Burrow app. The animal and colour a person shows live in the shared profile fields `Look.Fields.animal` (`avatar.animal`) and `Look.Fields.color` (`avatar.color`), not in each app's own keys. The default animal for someone without one is `Look.animal(forKey:)` from the shared `Look.defaultAnimals`, and `Look.animals` names every animal any app may show, so two apps never draw the same person differently. A picture still wins. What to do: `Look.Fields(preset:color:nickname:favorite:)` is now `Look.Fields(nickname:favorite:formerAnimal:formerColor:)`; pass your old animal and colour keys as `former…`, and each device moves its own profile's values to the shared keys when it opens. `Look(otherPresets:)` and `look.preset(forKey:)` are gone; use `Look.animals` and `Look.animal(forKey:)`. `presets` stays: it is what your picker offers.

## 0.50.1

- Fix: creating a group, or adding someone, failed with "a device of … has not shared its group keys yet" when any device on a member's list (also one of your own, or one that no longer exists) had never shared its keys. The group is now made with the devices that are ready, and each other device joins, with the history, once its keys reach any member. Group entries now use wire 3: an app on wire 2 shows as needing an update and cannot read groups made this way. Errors name people by their profile name, never by a key.

## 0.50.0

- BurrowModel: `listedChats` is the chat list every app should show: Saved Messages first, then chats with messages, groups the person is in, and groups not on this device yet only when they hold messages. No empty chats with people, no groups the person left. `chatTitle(of:)` returns a `ChatTitle` (`.savedMessages`, `.group(name)`, `.groupNotHere`, `.person(name)`, `.stranger(code:)`) so no chat is ever shown without a name; the app words and translates each case. `Friends.groupConversationPrefix` is the `group-` prefix.

## 0.49.1

- Fix: when the DHT's socket stopped working (iOS reclaims a suspended app's sockets), the DHT client retried in a busy loop: one core at full use and a log full of one warning. It now waits and opens a new socket, pausing longer while the failure lasts. One log line can no longer flood the log either: after 50 lines from the same place in 10 s, the rest are left out and counted. No API change.

## 0.49.0

- Records and public room listings also go through pkarr relays (HTTPS gateways to the DHT, reached through the proxy), so they still arrive where UDP is blocked. Defaults: `https://pkarr.pubky.app`, `https://pkarr.pubky.org`. Recovery announcements stay on the DHT and Nostr. `defaultPkarrRelays()`, `probePkarrRelay(url:)`, `BurrowNetwork.pkarr` (nil means the defaults), and `diagnose().boards` lists each pkarr relay. In BurrowModel, `Relays.Kind.pkarr` lists them with add, remove, restore and probe like the other lists. CLI: `--pkarr <url>|none`.
- **Breaking**: `setNetwork(relays:nostr:)` is now `setNetwork(relays:nostr:pkarr:)`. Pass `relays.list(.pkarr)`, or `defaultPkarrRelays()`.

## 0.48.0

- **Breaking** for exhaustive `switch`es over `BurrowEvent` (add the case or a `default`): `BurrowEvent.mailChanged(status:)` whenever this device's email state, address, note or last received/sent time changes. BurrowModel sets `mailStatus` from it, so apps stop polling `loadMail()`.

## 0.47.2

- Fix: a device linked while the keeper was away waited for the keeper to come back before it joined the person's groups. Any of the person's devices already in a group now adds it, and the new device gets the group's history.

## 0.47.1

- Fix: Burrow's default chatmail relay list was not reachable from Swift (`MAIL_RELAYS` is Rust only); `defaultMailRelays()` returns it, for a "restore defaults" button next to `setMail(_:)`.

## 0.47.0

- Email as one more way to reach a device that is away, on by default: each device makes an address on a chatmail relay (or uses an IMAP/SMTP account the person gives), friends and own devices learn it inside the circle, and what waits for the device (messages, edits, read marks, profile changes, own-device state, saved messages) also goes there as an OpenPGP-encrypted mail of the already sealed items, fetched over IMAP IDLE and deleted. New: `mailSettings()`, `setMail(_:)`, `mailStatus()`; types `MailSettings`, `MailAccount`, `MailServer`, `MailSecurity`, `MailStatus`, `MailState`; `BurrowNetwork.mailRelays` (nil = Burrow's list, `[]` = none; tests should pass `[]`); `Diagnosis.mail` (IMAP and SMTP logins); `MAIL_RELAYS`. BurrowModel: `mail`, `mailStatus`, `loadMail()`, `setMail(_:)`, and `networkCheck()` prints an Email section. Saved state moves to format 9 (older saved states still read). CLI: `burrow mail`, `run --mail`.

## 0.46.0

- A wire version: apps send the version of Burrow's wire format they speak and the oldest they still speak, signed in the handshake (`WIRE`, `OLDEST_WIRE`; releases before this one count as 1, so they show as needing an update). `FriendInfo.compat` and `DeviceInfo.compat` (`Compat`: `.compatible`, `.theyNeedUpdate`, `.weNeedUpdate`, nil until met) say whether the other side can work with this one. A room host turns away guests on another version, and `Room.join` throws the new `BurrowError.TheyNeedUpdate` / `.WeNeedUpdate` for such a host. BurrowModel: `Person.compat`, `OwnDevice.compat`, `Notice.theyNeedUpdate` / `.weNeedUpdate` and `Notice.of(error)`.

## 0.45.0

- Fix: own-device history sync handed a device linked later the conversations, reads and clear marks of groups the person had left, so the new device listed a group it could never open. Only groups this device is still a member of are offered now.
- **Breaking** for exhaustive `switch`es over `BurrowEvent` (add the case or a `default`): `BurrowEvent.syncing(device:conversations:messages:)`: when an own device offers history, how many conversations differ and how many messages are coming. BurrowModel: `historySync` (`expected`, `received`, `fraction`) while history is arriving, nil once it is all here.
- BurrowModel: the name chosen while linking is kept until renaming this device succeeds, instead of being dropped when the first try fails.

## 0.44.2

- Fix: a Nostr relay that refused a connection (a proxy answering 503 while its own route flaps) made public-room watches back off for up to a minute and left a listing off that relay until the next refresh; a refusal is now tried again every second within the usual 8 s wait, for listings, watches and record lookups.

## 0.44.1

- Fix: a guest who left a room on purpose showed on the host as away, its place kept for a minute; the host now lets it go at once (`.left`) and the place is free. A guest whose link drops is still kept as away.

## 0.44.0

- Saved messages: a conversation with yourself, with your own person id as the conversation id. `send`, attachments, edits and deletions work as in any chat; the messages reach only your own devices, also one that is away (friends you both meet hold them). BurrowModel: `savedMessages`, `isSavedMessages(_:)`.

## 0.43.0

- The default (`proxy` nil or `"auto"`) follows the system proxy as it changes instead of reading it once at start: relay, Nostr, push and mailbox connections switch over within 30 seconds or on `catchUp()`. Relay connections in this mode always go through Burrow's loopback bridge.
- `Diagnosis.proxy` says which proxy is in use; BurrowModel's `networkCheck()` shows it first. Failed Nostr connections are logged.
- Rust: `Settings.proxy` is a `Route` (`Route::fixed`, `Route::system`, `Route::following`), `Proxy::pick` returns it.

## 0.42.0

- Fix: a device could show a friend's old name for a while (the name given when the friendship was asked) although it had the current profile: the app layer kept its own copy of friends' profiles, filled only by some paths. `FriendInfo.profile` now always comes from the one profile each device keeps, which own devices sync; a profile heard before the friendship completes, or synced before the friend is known, is kept instead of dropped.
- A profile change now also reaches friends who are offline: it is sent to each friend like a message, so common friends hold it until the friend is back.

## 0.41.1

- Fix: joining a room sometimes hung for 30 s and failed with "the host did not show it knows the room's secret". A host on a runtime with several threads could open the stream of chat lines before the roster, and the guest waited on it; the host now opens the roster first. A guest can still meet the old order on a host older than this version.

## 0.41.0

- BurrowModel: replies (`ChatMessage.replyTo`, `send(..., replyTo:)`), moments (`moments`, `postMoment`, `comment`, `like`, `deleteMoment`), invites with uses and expiry (`invites`, `newInvite`, `revokeInvite`), mailboxes (`mailboxes`, `addMailbox`, `volunteerMailbox`), wake-up targets (`push`, `setPush`, `PushChoice`), the attachment storage cap (`storageCap`, `setStorageCap`, `storageUsed`) and `restoreRoot(phrase:)`.

## 0.40.0

- **Breaking**: `Presence.playing(titleId:game:room:)` is now `.active(activity:room:)`: what a person is doing is the app's own bytes, opaque to Burrow (encode the app's fields into `activity`), with an optional room; `activity` and `room` are at most 1 KiB together. `setPresence` throws for a larger one. On the wire presence is kind 40; kind 5 from 0.39 and older is ignored, so a peer on an older release shows as online. BurrowModel: `Person.Status.playing` is `.active`, `Friends.setPresence` shows a refusal as `notice`.

## 0.39.0

- **Breaking**: BurrowModel's `send(_:to:)` and `send(files:caption:to:)` return the sent `ChatMessage?` instead of a `Bool` (test with `!= nil`), so an app can find its message again. `edit(id:to:in:)` edits one of the person's own messages by id.

## 0.38.0

- New Swift product `BurrowModel`: the observable state an app builds its screens on (`Friends`: the circle's lifecycle, own devices and linking, profile, friends and requests, notes, synced settings, chats with attachments and delivery states, groups, friend codes, relays and boards, the network check). It depends on BurrowKit only; the app passes its taste in as a `Look` (link scheme, profile field names, avatar presets, colours, made-up names) and its own log. Subclass `Friends` to add app state; the `open` hooks (`prepare`, `didOpen`, `closing`, `cleared`, `refresh`, `handle`, `catchUp`) say when.

## 0.37.0

- **Breaking**: `InboxEntry` gains `held` and `BurrowEvent` gains `.held(person:ids:)`: a sent message is held once a common friend, another own device or a mailbox has stored it for the friend. Show a clock until then, held, then the tick from `delivered`. Saved inboxes keep reading.
- Fix: a message to an offline friend was not handed to a common friend who was already connected (it was seeded only when the sender next met that friend). It now is, 3 s after sending, and again whenever a hand-over to the friend fails; meeting a friend hands it every message still waiting for a friend who is not online, also while a hand-over is under way.
- Delivered and held marks of sent messages reach every own device, also one that was away when the friend took the message (live between own devices and carried by friends like other own state).

## 0.36.0

- `setLog(path:filter:)` and `defaultLogFilter()`: Burrow writes its log to a file the app chooses, rolled over at 4 MiB to one older file; `path: nil` stops it. Apps should point it into their log folder so connection problems can be read later.
- Own-device state (friends and their keys, removals, own profile, notes and settings) now reaches an own device that is never online at the same time as the others: friends they both meet hold a sealed copy, the same way they hold messages. Nothing for apps to do; `.synced` fires when such a copy changes something.

## 0.35.0

- **Breaking**: `BurrowError` gains `.Network(message)` for failures of the network itself: a device, relay or mailbox that did not answer, a broken or reset connection, a board that took nothing. Apps can tell "try again later" apart from a refusal by the case instead of reading the message. Such errors used to arrive as `.Inner`.

## 0.34.0

- **Breaking**: `publicHost(topics:places:payload:name:)` takes a list of topics (1 to 8; duplicates count once) and lists the same room under each of them on the DHT and Nostr, refreshing and withdrawing them together. Pass `[topic]` for one. It throws unless every topic got listed on at least one board. CLI: `lobby host <topic>[,<topic>...]`.

## 0.33.1

- `apple.sh` builds only the slices named in `APPLE_PLATFORMS` (`macos`, `ios`, `ios-sim`, space-separated; an unknown name fails); unset or empty builds all three as before. No library change.

## 0.33.0

- **Breaking**: Burrow no longer knows app concepts. A profile is `Profile { name, picture, fields }`: a name, an optional picture (hash) and the app's own fields, `[String: String]` with keys `<app>.<name>` (at most 32, keys up to 64 bytes, 1 KiB in all). Burrow signs, delivers and syncs them without reading them. `setProfile(name:fields:)` replaces name and fields; `setPicture(bytes:)` sets or clears the picture; `animals()`, `NewAvatar` and `Avatar` are gone, and `CodeMatch` carries `fields` instead of `animal`. Apps keep an animal, a colour or anything else in their fields (e.g. `nx2a.animal`, `nx2a.color`) and draw their own fallback when a field is missing. Friends on 0.32 or older still show the name and picture; their old animal reads as no fields.
- A friend's profile now reaches all of a person's devices: it is told to each device (remembered per device, so one that was away gets it when back), and every device passes the friends' profiles it hears on to its own other devices.
- Synced across a person's devices, newest change wins: own profile fields, notes per friend (`setFriendNote(person:key:value:)`, `FriendInfo.notes: [String: String]`, e.g. a nickname or favourite), app settings (`setSetting(key:value:)`, `setting(key:)`, e.g. what friends see) and the read-receipt switch. **Breaking**: `BurrowEvent` gains `.synced` (another own device changed notes or settings; refresh them).
- Friend code cards carry the profile fields (card version 2); cards from 0.28 to 0.32 are not read.

## 0.32.0

- Blind mailboxes, opt-in on both sides and off by default. A device can volunteer as a mailbox with its own limits (`volunteerMailbox(limits:)`, `defaultMailboxLimits()`; total, per sender, largest item, days kept; bigger items refused) and gives out a link; a person adds mailboxes they trust (`addMailbox(link:)`, `mailboxes()`, `removeMailbox(link:)`), and their friends then leave messages that cannot reach them there, to be fetched on the next catch-up. The holder sees daily-rotating box ids, padded sizes and times, never person ids, IPs or contents; only the person's friends can deposit, only the person can fetch. See design.md, Mailboxes, and the threat table.
- A short message is no longer also posted as a letter while the friend is connected (0.31 did so for messages another own device had already delivered, which made idle devices busy).
- Wire kind 35 (`Mailboxes`) carries a person's mailboxes to each friend.

## 0.31.0

- A short direct message (no attachments, text up to 222 bytes) still undelivered 30 s after sending is also posted as a letter on the DHT and Nostr, by the sender and by any own device covering it, so a friend gets it even when no device of the sender is online at the same time. The recipient shows it as the message (same id, kind `direct`), once, whichever arrives first; the letter is withdrawn when the message is delivered. A device on 0.30 or older shows such a letter as a letter, with a short binary prefix.

## 0.30.0

- Relays and boards can change while running: `setNetwork(relays:nostr:)` swaps the iroh relay map and the Nostr boards without a restart and republishes this device's records to the new boards. `defaultRelays()` and `defaultBoards()` give the built-in lists, and `probeRelay(url:)` / `probeBoard(url:)` check a URL before it is added.
- The network check and the home relay choice now probe relays through the proxy when there is one, as the connections themselves go.

## 0.29.0

- A direct message sent from a phone that then goes offline still reaches a friend who is away: another device of the sender that got its copy (a laptop left open) delivers it, and if it cannot, hands it to a mutual friend, also one who comes online later. Before, only the sending device handed messages to mutual friends, and only to those online at that moment. No API change.

## 0.28.0

- **Breaking**: the friend code is now 16 letters and digits (Crockford base32, `XXXX-XXXX-XXXX-XXXX`, 80 bits of the person id) instead of 12 digits. Apps that show or lay out `friendCode` need room for the new form; there is no compatibility with the old codes.
- A new friend now gets the current presence (game, room) the moment the friendship forms, on both sides, instead of only at the next session or `setPresence`.
- Every board record and public room listing works with only the DHT or only Nostr reachable, now checked by tests that run friend requests, friend codes and public rooms with one board each.
- Add a friend by code: `findByCode(code:)` finds the person through a daily record their devices publish (DHT and Nostr), checks the publishing device belongs to them, and returns their name, animal and an invite to pass to `request`. Input ignores case, dashes and spaces and reads I/L as 1 and O as 0.

## 0.27.0

- Public rooms are also listed on the mainline DHT, so they open and are found where Nostr relays are blocked (mainland China): 16 shared slots per topic, read every 30 s. A room opens once either the DHT or a Nostr relay takes its listing; with both turned off, hosting and watching say so. Listings over 1000 bytes (payload over about 750 bytes) stay Nostr-only. No API change.

## 0.26.1

- Public rooms open on slow or proxied links again: the room's node starts on the relay the main node is home on and checks again every 15 s for up to a minute, and relay checks get 10 s instead of iroh's fixed 3 s, through a vendored iroh 1.6.0 (`vendor/iroh`). Before, through a proxy or from mainland China, hosting said "no relay answered". The main node's home relay also settles faster on such links. No API change.

## 0.26.0

- Group messages you send now turn delivered: a member that takes new entries answers with what it holds, and your device marks your own messages it holds as delivered and emits `Delivered` for the group conversation, as for direct messages. Before, they stayed undelivered forever.
- Home relay also by latency: the Reach message (kind 34) now carries the milliseconds of each reached relay, and among the relays reached by the most friends a device takes the one with the lowest sum of its own time and the friends' median time, keeping the current home unless another is more than 20% quicker. Devices on 0.25 cannot read the new Reach and simply ignore it. No API change.
- Network check: the home relay shows the time measured by the relay check instead of 0 ms.

## 0.25.1

- Test fix only: the seeding test now checks that a friend holds nothing in its blob store, instead of measuring the circle's size, which a friend's weekly receive key (about 4.6 KB) can grow during the test. No change to the library.

## 0.25.0

- Home relay by what friends reach: devices check every relay they know every 10 minutes, tell friends and own devices which they reached, and home on the one most of them reach (re-advertised as their address), falling back to the nearest when it stops answering. No API change.

## 0.24.0

- A system proxy (iOS/macOS settings, or `HTTPS_PROXY`/`ALL_PROXY`) is now picked up by default for relay, Nostr and push connections while direct paths stay open: `BurrowNetwork.proxy` nil or `"auto"`. `"none"` turns it off; `"system"` or a URL still sends everything through the proxy. The proxy is read when the device starts.
- docs/relays.md: a Docker Compose recipe for a self-hosted relay and notes for the mainland.
- CLI: `--proxy auto|system|none|<url>`, auto by default.

## 0.23.0

- Direct messages get coarse forward secrecy: each device makes a new receive key every week, friends and own devices seal items to it, and its secret is deleted after 70 days, so a device taken later opens only items recorded in the last 70 days or so. No API change; stored state from earlier versions reads.

## 0.22.0

- Fix: hearing an old or differently mapped address for a connected device no longer drops the session (sessions to a phone behind carrier NAT, or after a restart left old address records, flapped every few seconds).
- `diagnose() -> Diagnosis`: relays, home relay, boards, addresses and each device's path, for a network check screen.
- `BurrowNetwork.extraRelays`: relays on top of the public ones, for a self-hosted relay.
- CLI: `diagnose`, `--extra-relay`, `BURROW_LOG` for logs.

## 0.21.0

- Read state: `markRead` syncs the read position across this person's devices; read receipts to the friend or group members (`Conversation.readBy`, event `.read(person:reader:upTo:)`), sent only when the position advances; `readReceipts()` / `setReadReceipts(on:)`, on by default and reciprocal. **Breaking**: `Conversation` gains `readBy: [ReadMark]`; handle `.read`.
- CLI: `read` sends receipts and syncs; `receipts [on|off]`; `conversations` shows `read_by`.

## 0.20.0

- Edit and delete messages, direct and group: `editMessage(conversation:id:text:)` and `deleteForEveryone(conversation:id:)` for one's own messages (events `.edited(person:entry:)` and `.retracted(person:id:)`, also for members who were away), `deleteForMe(conversation:ids:)` and `clearConversation(conversation:)` on all of this person's devices. **Breaking**: `InboxEntry` gains `edited: UInt64?` and `retracted: Bool`; show "message deleted" for a retracted entry and "edited" when `edited` is set. Stored conversations read as before.
- CLI: `edit`, `unsend`, `delete`, `clear`; messages show `edited` and `deleted`.

## 0.19.0

- A message sent from one device reaches the person's other devices even when they were away at the time and the sending device is gone by then: the friend passes it on.
- One person's devices fill in each other's conversations (direct and group) when they meet, so a device linked later or away for long gets the history. **Breaking**: handle the new `BurrowEvent.history(person:added:)` by reloading that conversation; its `seq` numbers changed.

## 0.18.0

- A running friend or own device now shows online while it is reachable: each device keeps a link to every friend and own device (on start, every 3 minutes for any without one, and on `catchUp`), so an idle friend no longer shows offline for hours after a dropped link or a restart.
- `FriendInfo.lastSeen`: when any of the friend's devices was last connected to this one.
- CLI: `friends` and `devices` show online state, presence and last seen (`devices` also the color); new `presence`, `device color`, `profile --animal|--picture`, `picture`, `forget`, `seeding`, `room paths|kick|ignore|send`, `lobby list|host|join`; `room say` now sends a chat line (`room send` sends the datagram it used to); `requests` also lists sent ones.

## 0.17.0

- Device colors: `setDeviceColor(device:color:)` from any of this person's devices, synced like names; `DeviceInfo.color`; `addDevice(..., color:)` sets one at linking. Saved state from earlier versions still reads.

## 0.16.1

- A fetch cut off midway keeps what arrived, so calling `fetch` again (after a pause or a relaunch) continues instead of starting over once a storage sweep had run; progress counts from what is already here. Partial data now counts toward the storage cap.

## 0.16.0

- `animals()` adds `cat` at the end; the order of the others stays, and new animals are only ever appended.

## 0.15.0

- A connected friend or own device that never called `setPresence` now shows `.online` instead of `.offline`.
- `animals()` lists the animal avatars; `setProfile` takes one of them, case and spaces ignored, and throws for others. The CLI's default animal is now `otter`.

## 0.14.1

- An attachment given no type (an empty `mime`, or `application/octet-stream`) is typed from its first bytes, then its name; the CLI's `--attach` relies on it, so pictures it sends show as pictures.

## 0.14.0

- Room lines: `BurrowRoom.say(text:)` and `BurrowRoomEvent.said(slot:name:text:sent:)`, in the host's order on every member, the last 20 for a joiner, nothing stored. Older guests skip them.

## 0.13.0

- `BurrowMember.link`: the host's measured round trip and path to each member, shown on every member's device. Older guests ignore it.

## 0.12.0

- `BurrowRoom.paths()`: per slot, the round trip from this device, whether it is direct, and the relay's host name when relayed.

## 0.11.0

- `close()` now stops all of a Burrow's background work, boards, proxy bridges and sockets even while the app still holds it, so profiles can be opened one after another in one process (each with its own storage service and folder).

## 0.10.0

- `renameDevice` works from any of this person's devices, for any of them, at once (no keeper needed); `DeviceInfo.label` shows the newest name. Saved state from earlier versions still reads.
- The toolchain is pinned in `rust-toolchain.toml` (Rust 1.100.1).

## 0.9.0

- `DeviceInfo.lastSeen`: when this device was last connected to each of the person's other devices (now while connected, 0 if never), kept across restarts.

## 0.8.0

- `setPresence(_:friends:)`: friends can get a different presence (say `.online`, or `.offline` to hide) while this person's own devices get the full one. `friends` defaults to the same value, so existing calls are unchanged.

## 0.7.0

- `setPresence` also reaches this person's other devices; `DeviceInfo.presence` shows each device's current presence, and changes arrive as `.presence` with this person's own id.
- A public room that closes right after a refresh no longer stays listed until it expires (each listing is stamped at least a second after the one before).

## 0.6.0

- Public rooms for strangers: `publicWatch(topic:)`, `publicHost(topic:places:payload:name:)`, `publicJoin(listing:name:)`, on room `kick`, `ignore`, `setPayload`, `isPublic`, `places`. Each runs on a throwaway identity, relay only, listed on Nostr with proof of work.

## 0.5.1

- Calling a non-async method (`setPresence(_:)`, `renameFriend`, room `close()` and the rest) from a thread without a Tokio runtime, such as the main thread, no longer crashes the app.
- Changing or clearing push targets now reaches own and friends' devices even when two devices dialled each other at once (older targets could come back).

## 0.5.0

- App layer: `setPresence(_:)`, `FriendInfo.presence`, `sentRequests()`, `forgetThisDevice()`; `AppleStorage(secrets: .files)` for Mac apps without a stable signing identity; files 0600, folders 0700. **Breaking**: implement `BurrowStorage.clear()`.

## 0.4.2

- Groups: a removed member's cut holds against a modified client (heads name only accepted membership changes, cut judged in the auth graph); a group secret dated over a day ahead is refused; a seat emptied by two rollovers is not counted and raises `.groupSeatEmptied` (CLI `group_seat_emptied`).
- Groups: a non-friend member device is dialled as soon as its address is learned.
- CLI: `profile` prints the avatar as JSON.

## 0.4.1

- Learning a device's address dials it at once when there is no session; a wholly new address replaces the old session.

## 0.4.0

- Groups follow rollovers and recoveries (`Moved` change); a device linked later joins existing groups; fixed a join that failed about half the time; catch-up lifts the two-minute member dial pause.
- Groups: `Remove` and demoting `Role` carry a cut so a removed person can't post with old heads; far-future entries wait. **Breaking** (group format): groups made with 0.3.0 can't be read; recreate them.
- **Breaking**: `request(invite:)` and `accept(person:)` lose `name`; call `setProfile` first. New `renameFriend`; CLI `profile --name`, `name`.
- **Breaking** (node users): confirm letters with `confirm(ids:)` like direct messages, or they come again and the friend keeps republishing.
- A device that never says it is ready is taken off the list again, also after the keeper restarts.
- One invite holds at most 16 open requests; a dead invite says so clearly.
- Writes give up after ten seconds, so a stuck friend device no longer stalls the sender.
- CLI: a closed pipe ends quietly.
- Nostr records can't be buried by strangers: the event author derives from the record's sealing key.
- **Breaking**: `InboxEntry.delivered` and `.delivered(person:ids:)` added; 0.3 inbox pages don't read, clear the app's storage.
- App store no longer loses changes on a cut-off flush; `send`/`post` save node state with the entry; pruning keeps attachments still named elsewhere.
- Friends close every session with a device that left its list.
- A burst of sends hands each message over once, not once per send.

## 0.3.0

- Added: app layer (`openBurrow`, `Burrow`, `BurrowStorage`, `AppleStorage`, events, inbox with retention), groups (library, network, Swift, CLI), moments, shared profiles, spam defence (limited invites, block, mute), LAN discovery over mDNS, Nostr relays as a second record store, own relays with `?token=`, proxies, friends passing address records to each other, recovery that brings friends back (recovery key, `Recover`, `Rejoin`), devices covering for each other, push wake-ups and `catchUp()`, seeding by mutual friends, attachments of any size over iroh-blobs, direct messages, and the `burrow` CLI as a full client and always-on device.
- Hardened: invite proof in the handshake, revocation closes all sessions of removed devices, attachments only to those entitled, items key-committed and dated, push only to public addresses, hybrid X25519MLKEM768 under QUIC, keeper handovers that can't fork, friend requests and answers kept and shared across devices, many fixes from a targeted re-check.
- Dropped from the roadmap: Tor, HTTP/3 mimicry, voice in rooms, public lobbies, non-friend holders (design.md).
- **Breaking** (saved state and formats): saved state, circle, items, records, device lists and groups from earlier releases don't read; start such a device fresh (link again).
- **Breaking** (state API): `saved()` / `nextSaved()` replace `circle()` / `nextCircle()`; `start(device:list:saved:network:data:storage:)` with `BurrowNetwork` (relays, proxy, nostr, lan); `storage: nil` is 2 GiB, 0 no limit.
- **Breaking** (delivery): call `node.confirm(ids:)` after storing direct messages.
- **Breaking** (linking): the list names its keeper; call `meeting.done()` after saving, and `takeKeeper()` then `taken(node:)` when `keeper`; `stored(node:)` is gone.
- **Breaking** (wire): removing a device gives every friend new keys (split pair secrets, `Request`/`Accept`/`Keys` v3, later v4); a stranger must show a live invite in the handshake.
- **Breaking** (Swift): `Message.moved(from:to:)` replaces `moved(person:)`; rooms' `join` throws on a wrong secret.
- **Breaking** (CLI): folder files moved under `v1/`; `confirm` and `letters` are gone; `--auto-confirm` is `--prefetch`; start again with `init` or `link`.

## 0.2.0

- **Breaking**: licensed MPL-2.0 from here (0.1.x stay MIT).
- **Breaking**: person and device replace player (`BurrowIdentity`, `BurrowDevice`, `BurrowDeviceList`); migrate with `BurrowIdentity.fromRoot(root: player.secret())` and a new `BurrowDevice`.
- **Breaking**: post-quantum handshake on every connection (X-Wing, ML-DSA-65 with Ed25519, device lists checked); 0.1 and 0.2 don't talk.
- **Breaking**: the node keeps friends, rooms are a plain slot API with secrets, DHT records are sealed under daily keys, letters and invites go through the node; update calls to the new `BurrowNode`, `BurrowRoom` and `readInvite`.
- Added device linking with codes and four words, keeper handover, device list chains and rollovers, versioned message envelopes, connection limits.

## 0.1.1

- Profiles and pictures (`Message.profile`, `pictureAsk`, `picture`, `hashPicture`, `maxPicture` 64 KiB); messages up to 65 KiB.

## 0.1.0

- The library as NX2Apple Online 1.5.4.1 ships it, in its own repository: crate `burrow`, Swift `BurrowKit`, types renamed from `P2p…`; `apple.sh` reads `BURROW_PROFILE`; wire unchanged (`nx2a-online`).
