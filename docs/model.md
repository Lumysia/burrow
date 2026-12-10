# BurrowModel

What `apple/Sources/BurrowModel` does that its names alone do not say. The app passes its taste in (`Look`), subclasses `Friends` for its own state, and builds its views on it.

## `Look.swift`

- **Look**: Everything an app decides about how people look and what its records are called: the link scheme, the profile and note field names (`<app>.<name>` keys, so the app's saved data keeps its keys), the presets it offers, presets other apps may set (`otherPresets`, shown as themselves, never as another preset), avatar backgrounds, device rings, and made-up names for a new person.
- **preset(forKey:)**: A person without a chosen preset gets one from their key, the same on every device; reordering `presets` changes it for everyone.
- **emoji**: Matched without regard to case; nil for a name no list has, so the app shows an initial, never a different preset.
- **ring(avoiding:)**: A ring for a new device: the first one no other device wears, else the least worn.
- **rings(filling:)**: Rings for devices that have none, oldest first. Every device works out the same plan from the same list, so the keeper can fill in all of them and any device its own.

## `Person.swift`

- **Avatar**: A picture when the profile has one, else the preset in its fields; nil when it has neither (a person on another app): the app draws its own.
- **nickname**: The name this person gave the friend (a note, synced to their own devices), shown instead of the friend's own.
- **lastSeen**: When any of the person's own devices last had one of the friend's devices connected (own devices share these times); nil if never.
- **compat**: On `Person` and `OwnDevice`: whether their app speaks this one's wire version, nil until met since start. Show "needs an update" or "update this app" from it instead of a button that cannot work; `Notice.of(error)` turns a refused join into `.theyNeedUpdate` or `.weNeedUpdate`.
- **Notice**: An open set: Burrow's own cases here, an app adds its own as `static let` in an extension. `failed` carries Burrow's reason.

## `Friends.swift`

- **Friends**: One circle on one device. `open()` opens it (`prepare` first, once, so the app can `place` it: data folder, keychain service, offline). Hooks for a subclass: `didOpen` after it opened, `closing` before it closes (switching identity, forgetting this device), `cleared` after a switch cleared everything, `refresh` and `handle` for its own state, `catchUp` when the app comes back to the front.
- **watchApp**: Back in front, Burrow redials friends and own devices and fetches what came meanwhile.
- **stayAwake**: On a Mac, App Nap would throttle an app in the background and its connections time out; the activity keeps it running while the Mac may still sleep when idle.
- **startBurrowLog**: Burrow's own log, once per process, in the app's log folder (`burrow.log`, rolled over at 4 MiB). It holds device ids and relay addresses, no message content.
- **setPresence**: Own devices always get `presence`; friends get `friends` when given, else the same. Kept and sent again when the circle opens; one Burrow refuses (an activity over 1 KiB) shows as `notice`. `Person.Status` is offline, online or active (doing something the app put in the activity).
- **rebind**: Closes this identity and opens another (its own folder and keychain service). Nothing of the old one stays on screen.
- **refresh**: The own profile's picture is fetched once when missing, then `refresh` runs again so the app sees it.

## `Friends+Devices.swift`

- **deviceLabel**: The Mac's computer name; on iPhone and iPad the model, since iOS gives an app the owner's name for it only with an entitlement.
- **placeholderLabel**: What a keeper calls a device it adds; the device names itself as soon as it runs (the name chosen while linking, else its default, numbered if taken).
- **seen**: Connected now (within the last minute), at a time, or never.
- **confirmed**: This side said the words match; linking finishes when the other side says so too.
- **justLinked**: A device was just linked on this side: the app says so until the person moves on.

## `Friends+People.swift`

- **setting**: Settings Burrow keeps on all of a person's devices (newest change wins). `settingsObservers` run when the circle opens and when another device changed one. `keepSettingsHere` keeps them in memory, for samples and tests.

## `Chat.swift`

- **ChatAttachment**: Plain values, so views never hold Burrow's record; `file(for:in:)` fetches it.
- **Delivery**: A clock while only this device has a sent message, held once a common friend, another own device or a mailbox keeps it for the friend, a tick once delivered.
- **inOrder**: A conversation reads in sent order: a message another device fills in later goes where it was sent.
- **Date(stamp:)**: Burrow stamps in milliseconds; a seconds stamp (older entries, some records) reads as is.
- **openChat**: The chat on screen: its latest messages are read in and marked read, and new ones are marked read as they come.
- **send(files:)**: Up to 16 files of any size in one message, with an optional caption. Burrow reads each file where it is; the other side fetches it as a stream to disk.
- **download**: `person` is who sent it (in a group, the author). Interrupted, it is kept as paused and goes on when the sender is back or the app opens again; `cancelDownload` stops it for good.
- **chatWork**: Chat failures go to `chatError` (shown in the chat), not to `notice`.
- **readReceipts**: Whether this device tells friends how far the person read and shows how far they did (both or neither).
- **deleteForEveryone**: Whoever already got the message may have kept a copy.
- **clearConversation**: Empties it on all of the person's devices; new messages still come in.
- **chatHistoryChanged**: Another own device filled in this conversation, so what is shown is read again.

- **replyTo**: The hex id of the message this one answers, in the same conversation; `send(..., replyTo:)` takes it. The answered message may not be loaded or may be gone.

## `HistorySync.swift`

- **historySync**: Set while another own device's history is arriving (a newly linked device, or one that was away); `expected` is the most any one device offered, since devices offering the same history are answered once. Nil when nothing is pending.

## `Moments.swift`

- **moments**: Newest first, loaded when the circle opens and kept current by `.moment` (sent again whole on every comment or like) and `.momentDeleted`. `loadEarlierMoments` pages back; Burrow keeps 30 days.
- **postMoment**: To chosen friends (`.friends`, all of them for everyone) or a group's members (`.group`), with up to 16 files.
- **comment**, **like**: Shown here at once; the author's devices pass them on, and each reader sees those of people they know.

## `Friends+Invites.swift`

- **invites**: Links with a use count and an expiry made by `newInvite` (nil: any number, the longest life). The plain `invite` link stays as it is. Reloaded when another own device changed them.

## `Friends+Mailboxes.swift`

- **mailboxes**: Mailboxes this device added; each device adds its own. `volunteerLink` is set while this device volunteers one, with Burrow's default limits.

## `Friends+Mail.swift`

- **mail**, **mailStatus**: this device's email settings (the account's password empty) and state, `mail` loaded on refresh and after `setMail(_:)`; `mailStatus` also follows `.mailChanged`, so it stays current without polling.

## `Friends+Push.swift`

- **push**: This device's wake-up targets, kept by the app's defaults per circle folder since Burrow gives them out but does not read them back. `PushChoice.ntfy` makes a target with a random topic: the topic is the secret.

## `Friends+Storage.swift`

- **storageCap**: Per device, kept in the app's defaults and passed to Burrow on every start; nil is Burrow's default.

## `Groups.swift`

- **ChatGroup**: Messages, unread counts and files go through the same calls as a friend's, with `conversation` in place of the person. `role` is nil once the person left or was removed.
- **FriendsDirectory**: Requests, friends online then offline (active before merely online, then the latest conversation, then by name), then groups.

## `Friends+FriendCode.swift`

- **findPerson**: Nil, with `notice` saying why: not a code, nobody has it, the person's own, already a friend, or nobody could be asked.
- **friendCode**: A typed code in its written form `XXXX-XXXX-XXXX-XXXX` (Crockford base32: I and L read as 1, O as 0, full-width input folded), or nil.

## `Relays.swift`

- **Relays**: One list per device, not per identity: what is reachable depends on the network the device is on. Nil means Burrow's defaults, so a device that never changed them follows Burrow's list as it changes. The app chooses the file.
- **Kinds**: `.relay` (https), `.board` (Nostr, wss), `.pkarr` (pkarr relays, https), each with its own defaults, probe and saved list.
- **canRemove**: The last relay stays: without one, people behind strict networks cannot be reached. Boards and pkarr relays may all go, since the DHT carries the rest.
- **read**: A list with an entry of the wrong scheme for its kind is ignored as a whole.

## `Friends+NetworkCheck.swift`

- **networkCheck**: Burrow's view of the network as plain text a person can copy to whoever helps them. Takes up to about eight seconds.
- **savedMessages**, **isSavedMessages(_:)**: the chat with yourself is the conversation whose id is your own person id; it is in `chatList` once it has a message, with no unread count and no delivery state.
- `listedChats` / `chatTitle(of:)`: which conversations a chat list shows and how each is named. A left group's state and conversation stay in Burrow (they can be read), but the list hides them; an empty chat with someone is hidden; a conversation of someone unknown is a `.stranger` with a short friend code, never "someone".
- Avatar: `Look.Fields.animal` / `.color` are the profile fields every Burrow app reads and writes. A person without an animal gets `Look.animal(forKey: person id)` from `Look.defaultAnimals`, the same in every app. An app's `presets` is only what its picker offers. On open, a device moves its own profile's `formerAnimal` / `formerColor` values to the shared keys once.
