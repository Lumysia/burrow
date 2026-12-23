# API contracts

What the signatures in `Sources/BurrowCore/API` don't show.

## Opening

- `Burrow.open(_:)` (product `BurrowAssembly`) gives an `Opened`: `.ready(Burrow)` when this folder holds an identity, or `.needsSetup(Setup)` with three ways in: `create` (comes with the `RecoveryPhrase`, to show and have written down), `link` (this new device shows a code, both devices compare four words, the keeper device approves; the last step is `.ready(Burrow)`), `recover` (from the phrase). Until one of them finishes nothing touches the network, so an app can run without an online identity and set one up later. `create` and `recover` either return the identity or keep nothing: after an error, or if the app is killed on the way, the next open asks for setup again, so no identity stays behind whose phrase nobody saw. A linked device is kept as soon as the main device listed it; when its first open fails, open again instead of linking again (setup throws `.notAllowed` in a folder that holds an identity).
- Setup isn't finished until the person has the phrase. After `create` and `replaceRootKey`, `Identity.unsavedRecoveryPhrase()` keeps giving it, also after a restart, until the app calls `confirmRecoveryPhraseSaved()` once the person says it is written down: ask at every launch and show it again when it isn't nil. After that nothing gives the phrase any more. Until then this device can't hand over the keeper role (`.notAllowed`), because the phrase would leave with it.
- Everything lives under `folder/identityName`, and secrets go to `secrets` under the identity name; one identity is open at a time, and `identityName` keeps several apart in one folder. The folder is excluded from iCloud backup: restored data can't be opened without this device's keys. Use `.keychain` on Apple platforms.
- `network` seeds this device's network options on its first open; after that `NetworkControl` owns them. Network changes take effect the next time Burrow opens, except switching mail, which applies at once.
- Opening throws `.invalid` when the proxy isn't a proxy address, rather than going online without it. With `.system`, a proxy script the system names is run too; if it can't be read, `check()` lists `System proxy` as failing. `Burrow.resetNetwork(_:)` puts the network options and server lists of a closed identity back to the ones the app passes and the defaults, so settings that don't open never lock an identity out.
- `fileRoots` names the folders files may be added in place from and fetched into (`FileLocation`).
- `Burrow.forget(_:)` removes a closed identity from this device without opening it or going online: its folder and every secret under its name. It refuses (`notAllowed`) on a keeper that still has other devices, like `forgetThisDevice`; an app with several identities uses it to drop one that isn't open. The result is `false` when the main device still lists this device, which then has to be removed there.
- `close()` stops everything; open again to continue. `catchUp()` retries every friend and device now, for when the app comes to the foreground.
- `FakeBurrow.open(needsSetup:)` gives the same shapes in memory, for previews and tests.

## Devices

- Removing a device can't take back what it wrote before the person's other devices and friends heard of the removal: whatever it wrote until then stays, on every device. After a fresh start that is until each friend's device hears of it. A friend's device that holds more of a removed device than the keeper can stretch its end in the conversations they share; a dishonest one working with a thief could use that to keep the thief's writes there.

- `forgetThisDevice()` signs this device out and forgets it here. A device other than the main one first writes a `left` note and waits up to 10 s until the main device reports holding it; the result is `true` when it did (the main device then removes this device from the list as soon as it processes the note, which an old app doesn't), `false` when it wasn't reached in time, and the device stays listed until it is removed on the main device. `Burrow.forget(_:)` works offline and never tells the main device.
- `takeOverKeeper(with:)` on any listed device makes it the keeper when the keeper is lost; with every device lost, `Setup.recover` starts again on a new device, keeping the same person. `forgetThisDevice` throws `.notAllowed` on a keeper that still has other devices: hand over first.
- `myProfile()` reads your own profile, which the directory doesn't hold (it lists other people); `profileChanged(me)` arrives when it changes here or on another of your devices.
- `identityChanged` for yourself (after `replaceRootKey` on the keeper, or when another of your devices sees it) means this device now belongs to the new person: close and open Burrow again. For a friend it means they replaced their root (`IdentityStatus.changed(to:)`) or a conflict was settled; nothing follows them until `confirmIdentity`, done after comparing safety codes in person.
- `deviceForked` names a device that signed two entries under one number; nothing more from it is accepted in that conversation.

## Friends

- `makeInvite`, and a new device's link code, wait up to 15 s for the device to reach a relay, so the link carries an address others can dial; a link made with no relay in reach carries none, and finders read the door records each device republishes when its address changes.
- `lookUp(invite:)` and `lookUp(code:)` reach one of the person's devices and show the profile it sends; they throw `notFound` for a ticket that is unknown, revoked, expired or used up, a code that was reset or switched off, and `unreachable` when no device of theirs answers (try again later). `sendRequest(to:)` needs an introduction from one of them in this run.
- Accepting, declining and removing are kept and told to the other person whenever any of your devices next reaches one of theirs, so they work offline; a decline tells the asker no, like a removal. If two of your devices answer differently while apart, an end wins and is told. Sending a request again through a new invite or code while one is pending asks again. Blocking ends a friendship and refuses the person's devices; unblocking leaves them a stranger.
- A request, an answer or an end goes out at once over a link, is told again whenever a device of theirs links or the app calls `catchUp()`, and while it is still owed this device keeps dialing (15 s, doubling to 2 min). `FriendDirectory.lastTried` holds when this device last tried someone it owes, and drops them once they answered; `sentRequests` with it shows a request still waiting.
- Logging: Burrow writes one line per step (`requests`, `relays`, `delivery`, `sync`) with short codes, outcomes and milliseconds, never content or keys. Without a sink they go to the system log under subsystem `burrow` on Apple platforms and nowhere on Linux; `BurrowLog.send(to:)` routes them into the app's own log instead.
- After a fresh start, friends come back as requests (`friendRequestReceived`) once they find the new device; accepting one brings back what that friend still holds of your conversations.
- A friend's `changed(to:)` identity becomes a friendship with the new person when you confirm it (`confirmIdentity(of:)`); the old one disappears from the directory.
- LAN discovery on Apple platforms needs `NSLocalNetworkUsageDescription` and `_burrow._udp` in `NSBonjourServices` in the app's Info.plist; without them the system blocks it and friends are found through relays and boards only.
- `friendCode()` waits until this device has the person's code: a device linked moments ago gets it with its first sync from another of the person's devices. It throws `closed` if Burrow closes first.
- `resetFriendCode()` stops new requests through the old code only; friends stay. Invite uses count people, so two of your devices that are apart may each let one more in; every request still needs a yes.

## Calls and errors

- Every call is `async` and safe from the main actor. Errors are `BurrowError`.
- Limits are in `Limits` (text 16 KiB, 16 attachments, activity 1 KiB, 12 devices, 64 group members) and in each kind's `maximumBytes`; going over throws `.tooLarge(limit:)`. A file has at most 2^20 chunks, about 80 GB.

## Events

- `Burrow.events()` gives each caller its own ordered stream. A message is stored before its event is sent.
- A message whose kind is registered with `reader: .app` arrives as `appMessageReceived`, never as `messageReceived`; it also arrives when it is backfilled history (`Message.arrival` tells). Its edits and unsends come as `messageChanged` like any other's.
- `messageReceived` carries `isMuted` (the app decides whether to notify) and `isFromMe` (sent from another of my devices). Backfilled history never arrives as `messageReceived` and never changes read state; it shows in `HistoryStatus` and in `Message.arrival`.

## Read models

- `DeviceList`, `FriendDirectory`, `ChatList`, `ConversationView`, `MomentFeed` and `HistoryStatus` are `@MainActor` and `@Observable`; bind screens to them directly. The display rules live in them: which chats are listed and in what order, titles (`ChatTitle`, `PersonName`, a stranger by short code), unread totals without muted chats, message status from delivery and receipts.
- `AttachmentDraft.original` is the file as picked when `source` is a smaller copy for showing; `Attachment.original` is absent when both are the same bytes. The original is fetched like any file, by `attachment.original.file`.
- `Files.keepAttachments(_:)` holds for this run only: call it after every open. `mediaTypes` are prefixes (`"image/"`), `space` counts only what keeping fetched, and such copies also count toward `setStorageLimit`. `nil` stops keeping and deletes what it fetched. A kept file is fetched to its place like any other (`fetch(_:to:)`), which then needs no network.
- `MomentFeed` holds its newest page from the moment the identity opens, and a `ConversationView` starts empty; `loadOlder()` pages back in both. New and changed messages and moments appear by themselves.
- `HistoryStatus` says per conversation and per gap whether history is complete, being fetched (from which device, how many, total only when known), waiting for a device that has it, or missing (past retention, or no device kept it). An expired carrier or mail copy is never a reason for missing. `overall` is fetching while any gap is, else waiting while any gap waits, else missing if a gap is missing, else complete.

## Conversations

- `send` to `.pair` needs a friend, to `.group` a role of member or above; a reply must be in the same conversation. Only the sender edits or unsends; unsending is a request: someone who already got the message, or a changed app, may keep it, so screens say so.
- `deleteForMe`, `clear` and `hide` follow the person to every device. `clear` and `hide` cover only messages the device held when they were used; a message that arrives later, even one sent earlier, shows, and brings a hidden chat back. `markRead(in:)` reads everything from others the conversation holds, not only what a view has loaded; it is shared with your devices, and with the conversation while read receipts are on (`setReadReceipts`, on by default, a setting of the person).
- Messages of a kind registered with `reader: .app` are between apps: no chat, count, last message or `clear` touches them. The receiving device's own registration decides, so register kinds right after opening; a kind it hasn't registered is shown to the person. Which kinds are the app's is remembered between runs.
- `messages(of:in:newest:)` gives the messages of the kinds asked for, oldest first, whoever reads them, and reads nothing else of the conversation. A retracted message is left out, and so is one `clear` or `deleteForMe` hid from the person.
- `search` matches any part of the text in any script, ignoring case.
- Groups: you can add your friends; members need not be friends with each other. A new member reads from the moment of their add, a removed member nothing after the removal; what a removed member wrote before others heard of the removal may be lost. Changes made at the same time settle the same way everywhere: a removal or a lower role wins over what that person did meanwhile, and of two admins removing each other the one who has been admin longer stays. An admin manages everyone below admin and the admins who became one after them, never the creator; `ChatGroup.manageable` lists whom you can remove or give another role, so screens offer it only there. A group made before this version has `isOutdated` set, no members and no role for you. It stays in the chat list with the messages it had until you hide it, and nothing can be sent there: say that it was made with an older version and offer to create it again.

## Moments

- `post` to `.friends` needs each person to be a friend, to `.group` a role of member or above; at most 16 KiB of text and 16 attachments (4 on a comment, which may have no text when it has an attachment); a moment is kept 30 days. A post can carry the app's own `payload` (an `AppPayload`, at most 4 KiB, `Limits.momentPayloadBytes`), which Burrow delivers with the moment without reading it, as it does an app message. Each friend in the audience learns only that they can see it; `audience` is filled for your own moments and group moments.
- Comments and likes are seen by everyone who can see the moment, including people who aren't your friends, so screens say so where people post, comment and like. Commenting and liking a group moment needs member or above. Only the author deletes a moment.

## Message status

`Message.status` is `nil` for other people's messages. Own messages go `sending` (only on this device), `held` (another of my devices, a mutual friend or a mail server took it; not a delivery and not a backup), `delivered` (one of their devices stored it), `read` (a receipt arrived, when receipts are on). Saved messages are `delivered` once stored.

## App data

- Register every kind at startup with `burrow.data.register(_:)`, before use; using an unregistered kind throws `.unregisteredKind`. Registering the same name with a different descriptor throws `.invalid`.
- A kind's merge rule and readers are its identity on this device for good: registering a stored name with another rule or readers throws `.invalid` on every later run, so an update that changes them uses a new name. `maximumBytes` (up to `Limits.kindBytes`, 120 KiB, so a key and its value fit one entry; more throws `.tooLarge`, in `FakeBurrow` too), a `MessageKind` version and retention may change in an update. Burrow stores and passes on every value whatever its size or version; each device reads only what fits its own descriptor (bigger values are skipped, newer versions decode as `.newerVersion`) until it updates.
- Concurrent changes to one key from devices that hadn't seen each other settle by hybrid time on every device alike; a change made after seeing another always wins. A remove takes away only what the removing device had seen, so an add made elsewhere at the same time stays.
- A message kind with `.days(n)` retention (not yet an app's own kind, see `queue.md`) is removed by its author's device n days after writing and then by everyone holding a copy; records keep their history.
- Records merge by the rule their type names; statuses expire after their `expiry` and reach only `readers`. Values a newer app wrote that this one can't decode are skipped, not thrown.
- `data.of(person)` reads what that person shares with this one: their records of kinds whose readers include friends, as this device holds them now. A stranger, or a kind for own devices only, reads as empty; `of(me)` is the own state. `data.others(changing:)` yields a person each time their shared records of that kind change here; it starts with no element, so read once after subscribing.
- Record keys and set elements are compared by an identity encoding: strings in Unicode NFC, -0.0 as 0.0, NaN as one NaN. A custom key type must encode equal values to equal bytes.
- `MessageKind.decode` tells a newer version (`newerVersion`, show "needs an update") from another kind and from malformed bytes.

## Files

A `FileRef` is the root digest of the file's chunk list plus its size, so the same bytes always give the same id; `FileRef(of:)` computes it for bytes in memory. A profile's `avatar` is a `FileRef` added with `.messageReaders`, which friends and the person's own devices fetch; a group's `avatar` (any file added with `.messageReaders`) is carried by the group, so its members fetch it from each other, friends or not. Readers: `.ownDevices`, or `.messageReaders`: people in a conversation whose message carries it, or your friends for a file no message carries. A fetch reuses chunks of any file already on the device (`FileProgress.reusedLocally`), takes the rest from several holders, and waits (`waitingForSource`) while none has it; a fetch that can't write its partial file (the disk is full) ends `failed(.storageFull)` instead. Fetching the same file to the same destination again continues where it stopped, also after a failure or a restart. The partial file is the destination with `.partial` added. Files added `inPlace` stay where the app keeps them, named as a `FileLocation` (a root the app names in `BurrowConfiguration.fileRoots` plus a relative path), so they survive the app's container moving; Burrow stops offering one that changes or disappears. Fetch destinations are `FileLocation`s too. `feed(from:)` adds a file (a `FileLocation`) that holds some of the same bytes at their real offsets, possibly with holes and still growing: every attempt from then on takes the blocks of it that verify, and calling it on a running fetch starts a new attempt; call it again (or `resume()` a paused fetch) to take what arrived since. A fed file with no holes and the file's full size is checked whole first and, when its root matches, copied to the destination (a clone where the file system can) without asking any source. `heldFromStart` counts bytes verified from offset 0 up to the first block still missing.

`FetchRoute.directOnly` is for files too big to send through a relay without asking. When every source online is reachable only through one, the fetch reports `waitingForDirectPath` and goes on by itself once a path turns direct, or at once after `allowRelay()`, which lets it use relays from then on.

## Presence and statuses

- `setActivity` (app bytes up to 1 KiB) reaches the person's own devices and friends over the links they have now; nothing is stored or relayed. A friend is online in `FriendDirectory` while any of their devices is linked to any of mine and shows the newest activity; offline carries when any of my devices last saw them.
- `setHiddenFromFriends` hides every device of the person from friends, including `ownAndFriends` statuses and the room in the activity; own devices still see each other.
- A status reaches its readers while linked and lasts until its kind's `expiry`; publish again to keep it, `nil` clears it. Values are at most 64 KiB.

## Rooms and channels

- Channels carry ordered messages and unordered datagrams; a channel survives path changes between direct and relay without the app noticing, and `paths` reports them (an empty list while the connection is being replaced). A lost connection comes back within 60 s with every message delivered once, in order; datagrams sent meanwhile are dropped. Past that the channel's `messages` ends with `ChannelError.closed`; `close()` ends it normally on both sides.
- `openChannel` reaches one's own devices and friends only (`.notAllowed` otherwise, `.unreachable` when no link comes up); ending a friendship closes its channels. Messages are up to 16 MiB, datagrams up to 64 KiB (bigger than the path allows still arrive, reliably).
- A friend room (`openRoom(access:guestLimit:)`) lets in anyone who holds its current ticket and proves a real Burrow identity, without asking the host: friends, or someone given an invite message (a group member who isn't a friend). The host sees who is in (`members`, and `roomGuestsChanged` events) and can `remove` them; removing keeps every device of that person out while the room is open. `.allFriends` (the default) puts the ticket into this device's status for friends (`Activity.room`, filled by Burrow, hidden while hidden from friends); `.inviteOnly` leaves it out, so only invite messages carry it. `setAccess` changes that at any time. `renewTicket()` voids the old ticket for new arrivals; people inside stay. Past `setGuestLimit`, joining throws `.full`; a ticket that isn't current or a removed person throws `.notAllowed`, bytes that aren't a ticket `.invalid`.
- A `RoomTicket` is opaque bytes the app may put into its own invite message or link; equal tickets compare in constant time.
- A public room (`openPublicRoom`, `publicRooms(in:)`, `join(_: PublicRoom)`) runs under a temporary identity kept only in memory, relay only, so strangers never see the person's identity, devices or friends. Its `details` are app bytes up to `Limits.roomDetailsBytes`. `join` waits for the host's `approve` (`deny` throws `.notAllowed`); `publicRooms(in:)` reads the announcements again every 20 s; a removed guest can't come back while the room lives. `block` is local to the one who blocks. The app shows its privacy notice before calling these.
- Host and guests use one `Room`: `send(_:to:)` and `sendDatagram(_:to:)` reach one `.member` or `.everyone`, always through the host, which forwards between guests; packets say who sent them. `members` starts with the host and gives each guest's selected path to the host and whether they're away. `block` drops one member's packets on this device only.
- A left room is gone for that guest; a dropped guest keeps their place for 60 seconds. `JoinedRoom.ended()` says whether the guest left, the host closed the room, the guest was removed, or the host stayed out of reach.

## Network

- Relays, Nostr relays and pkarr relays are per-device lists (`ServerList`), defaults marked `isDefault`, `restoreDefaults` puts a list back. `probe` checks reachability and speed before `add`. `add` and `update` throw `.invalid` for an address or proxy that opening couldn't use; one already stored is skipped at open and shown as failing in `check()`. The last relay can't be removed (`.notAllowed`); the other lists may be emptied.
- An access token given to `add` is kept in the secret store, never in settings; `Server.hasToken` says one is set.
- `replaceMailAccount` makes a new address for this device's mailbox.
