# Queue

Known gaps, most likely to matter first.

- `KeychainSecrets` has no automated test: the data-protection keychain needs a signed app with a keychain access group, which `swift test` doesn't have. Check it in the first signed app build.
- There is no real `Burrow.open(_:)` yet; it arrives with the assembly once the network, sync and social modules exist. Until then apps open `FakeBurrow`.
- Record entries are never pruned and a new device replays all of them; snapshots (state plus the dots they cover) would let new devices start from one entry. Their test: a record at 1, a message at 2, a removal at 3, a snapshot covering 1 and 3; 2 must still arrive, the old add stay removed, and a new concurrent add survive.
- Tombstones of retired origins in friends' copies are kept for good (one row per removed or replaced value per friend); dropping them needs to know every device of the writer has seen the removal.
- What a device handed to a carrier is remembered in memory only; after a restart the next parcel starts from the last report, so some entries travel twice.
- Every record change is its own signed entry (about 3.4 KB of signature); batching changes made together into one entry would cut that for read positions and delivery marks.
- Logs aren't split into reader segments yet: every member device of a scope gets every entry of it. Groups need it (someone who joined later or left for a while); it arrives with B6's membership history through `Membership`.
- Apps can't read a friend's `ownAndFriends` records yet: the engine has them per pair scope, but `AppData` has no call for another person's values.
- A forked log (one author, one number, two entries) stops that log and is recorded, but nothing tells the person yet; B4 decides how.
- `Setup` and `Linking.ready` are wrapped by the assembly: `BurrowPeople` gives `LocalPerson.create`, `.recover`, `NewDeviceLink` and the saved person, not a `Burrow`.
- A link code's short code is three words for display only; typing it instead of scanning needs a board lookup.
- If the keeper stops between applying a held note and writing its raised end note, that raise waits for another held note: notes are handled as they arrive, not replayed on start.
- `Device.lastSeen` isn't filled yet; the times are in `burrow.last-seen` (`Presences`), `DeviceList` doesn't read them.
- Hiding and last seen don't follow a root move (`FriendKinds.moved`).
- Presence travels only on links that exist; nothing dials friends to show them online until the assembly wires `LinkKeeper`.
- A removed device learns it was removed but keeps its data and keeps writing locally; peers refuse what it writes.
- A hostile peer can report a huge `highest` in its holdings and keep a gap "waiting" forever.
- Devices other than the author keep entries past retention until the author's prune note reaches them.
- The `fetching` state isn't covered by a test: the in-memory network delivers before it can be seen. B2's test network can slow a link down.
- A handshake that fails on versions reports `ChannelError.unreachable`; apps need to tell "peer needs an update" from "this app needs one". Needs a `ChannelError` case from B1.
- The listener shows its hello to anyone whose claimed device its directory admits before any proof; binding the iroh endpoint id into the address records (B5) would let it check the endpoint first.
- Room links may want a 1 s keepalive (the old rooms used it) while ordinary links keep 5 s; iroh sets keepalive per endpoint, so this needs a per-connection transport setting.
- `BurrowTestNetwork` is package-only; apps get it as a product once `Burrow.open` exists.
- Every consumer of the package downloads the shim binary, even one that only uses `BurrowCore` and `BurrowFake` (SwiftPM needs every binary target of a used package). Moving the binary target into its own small package repo lets SwiftPM prune it for those consumers (checked with throwaway packages); worth doing if app CI time suffers.
- The headless Linux device needs `Burrow.open`, so it comes with the assembly; the network module itself already builds and runs headless on Linux (CI).
- Public-room announcements live on Nostr only; a DHT path needs a pointer format that fits 1000 bytes.
- Nostr reads are one-shot queries; a room list that updates live would want a subscription.
- Mail is fetched on demand; IMAP IDLE would let a device that stays up (the Mac, the Linux device) hear mail at once.
- `NetworkReport` has no copyable text form yet; the report's text belongs next to the public type.
- After a root replacement or a confirmed change, groups still name the old person: moving them is B6's; the assembly reopens Burrow as the new person.
- `forgetThisDevice` on an ordinary device doesn't ask the keeper to remove it; it stays listed until removed.
- Fork reports are kept in memory, so a restart reports a forked device again.

- `BonjourNetwork` has no automated test (Linux CI has no Network.framework, and macOS runners may block multicast); check it in the first signed app build on two devices on one Wi-Fi. Linux has no LAN discovery.
- Two devices of a person writing a door or code card in the same millisecond leave one of them on the boards at random; a finder that reaches an offline device tries again later.
- The address book's cache and the held pointers are in memory; after a restart the first dials read the boards.
- A request's reply slot is published until the request is answered or ends; a request nobody answers keeps it for as long as the asker keeps the request.
- `held` from a mutual friend or mail needs B8's held marks; only `held(.ownDevice)` shows today.
- Unread counts and summaries are recomputed per conversation on every change; a very long chat list would want them kept incrementally.
- Files are served only once complete; serving chunks of a partial fetch would spread a big file faster in a group.
- File reads, writes and digests run on the file service's actor; a many-GB fetch should move them off it.
- A fetch dials every holder it knows at once; a 64-person group would want a few at a time.
- `setStorageLimit` covers only Burrow's own copies (`.copy` adds); fetched files live where the app put them.
- iroh's own relay-to-direct switch inside one connection isn't exercised by a test: on the loopback test network iroh holepunches before the Burrow handshake ends, and nothing can take a direct path away mid-connection. A test switch in the shim that drops a device's direct UDP would let us measure failover time for game traffic (iroh's path idle timeout is 15 s); per-path keepalive and idle can be set on noq paths but iroh 1.7 doesn't expose them.
- A live channel buffers up to 16 MiB of unacknowledged messages per direction while its connection is being replaced; `send` waits beyond that.
