# Changelog

Every release is a git tag. One line per change; **Breaking** says what to do. Entries for the Rust releases up to 0.51.4 are on the [`rust`](https://github.com/Lumysia/burrow/blob/rust/CHANGELOG.md) branch.

## Unreleased

- A message written the moment a friendship begins or you are added to a group now arrives as `messageReceived` (unread, `.live`), even when it reaches you before you learned of the friendship or the add; only what your person had before this device existed arrives as quiet history.
- A short text to a friend who stays offline also goes as a sealed note on the boards: it shows on their side at their next catch-up and comes back `received` once they acknowledge it.
- `Limits.kindBytes` (120 KiB) is the largest `maximumBytes` a kind may register with; `FakeBurrow` now refuses bigger kinds with `.tooLarge` as the real registry does.
- A file fetch no longer stalls in `waitingForSource` when a holder that is still connected fails once; it tries again with backoff.
- `Burrow.open(_:)` in the new `BurrowAssembly` product opens the real Burrow: `.ready` with every area working between devices, or `.needsSetup` whose `create`, `link` and `recover` start it (docs/api.md, Opening). Link codes now carry the new device's address, so a scanning device can reach it over the internet.
- `Readers.ownFriendsAndGroups`: a record kind whose values also reach the members of every group you are in (a status kind can't use it). Messages to a group member who isn't a friend now reach them through mutual friends and mail while they are offline.
- Group members who aren't friends find each other's devices through group address records; a member who was removed or left can't look them up from then on.
- When a group member replaces their root key, their seat, role and history move to the new identity on every member's device (`groupChanged`); `FakeBurrow.changeIdentity(of:)` moves the simulated person's seats the same way.
- **Breaking** `FakeBurrow.knock(on:from:)` is `async`: add `await`. A fake room's public listing is updated before `remove`, `leave` and a join return.
- `FakeBurrow` follows the real group and moment rules: groups take only friends, inviters add only readers and members, adding a member twice is refused, posting, commenting and liking in a group needs member or above; `changeMyRole(to:in:)` simulates an admin changing your role. A group can be created with 63 others (64 in all).
- **Breaking** Rooms are one `Room` for host and guest: `members` (host first, with `isAway` and the selected `path`), `messages` and `datagrams` as `RoomPacket`s, and `send(_:to:)` / `sendDatagram(_:to:)` to a `.member` or `.everyone`; the host forwards between guests. `HostedRoom.arrivals`, `guests`, `RoomMember.channel` and `JoinedRoom.channel` are gone (read `members`, send through the room); `JoinedRoom.ended()` says why a room ended.
- Moments work between devices: post to chosen friends or a group, comment, like and delete; comments and likes reach everyone who can see the moment (docs/api.md, Moments). **Breaking** `MomentComment.id` is a `CommentID` instead of a `MessageID`.
- Groups work between devices: create, add (your friends), remove, roles, rename, avatar, mute, leave; a new member reads from their add and a removed member nothing after (docs/api.md, Conversations).
- Files and attachments work between devices: files are split by content, fetched from several holders, reuse chunks already on the device, and continue after a pause or restart (docs/api.md, Files).
- Conversations work between real devices: one-to-one chats with friends and saved messages, edits and unsending, read state and receipts shared across your devices, delete for me, clear, hide and search (docs/api.md, Conversations).
- After a fresh start friends reappear as friend requests once they find the new device, and confirming a friend's new identity carries the friendship over (docs/api.md, Friends). LAN discovery needs `NSLocalNetworkUsageDescription` and `_burrow._udp` in `NSBonjourServices`.
- **Breaking** A friend code is no longer the person id's first 80 bits: read it with `try await Friends.friendCode()`, which waits until a newly linked device has the code, and replace it with `Friends.resetFriendCode()`; friends made through the old code stay. A stranger's short code is `PersonID.shortCode` instead of `friendCode.shortCode`, and `FakeBurrow.friendCode(of:)` gives the code of a simulated person.
- `Identity.takeOverKeeper(with:)` makes this device the keeper with the recovery phrase when the keeper is lost; `BurrowEvent.deviceForked` says a device signed two different entries under one number, so its writing has stopped (docs/api.md, Devices).
- **Breaking** Burrow is a Swift package now: depend on `BurrowCore` (and `BurrowFake` for previews and tests) from this repository's root instead of `BurrowKit` and `BurrowModel` under `apple/`. It doesn't talk to the Rust releases; accounts move over with a one-time conversion that keeps each recovery phrase.
- **Breaking** Files added in place and fetch destinations are `FileLocation(root:path:)` under roots the app names in `BurrowConfiguration.fileRoots`, instead of absolute URLs.
- A record kind's merge rule and readers can't change under the same name, even across app updates; `maximumBytes`, message versions and retention can (docs/api.md, App data).
- **Breaking** Record keys and set elements match by Unicode NFC and treat -0.0 as 0.0, and dictionaries with non-string keys (`Int` included) encode as sorted pair arrays.
