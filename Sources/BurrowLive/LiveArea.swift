import BurrowCore
import BurrowFriends
import BurrowPeople
import BurrowSync
import Foundation

package final class LiveArea: Live, StatusEngine {
    let board: StatusBoard
    let presences: Presences
    let channels: LiveChannels
    let rooms: FriendRooms
    let publicRooms: PublicRooms
    package let calls: CallBoard
    let engine: SyncEngine

    package init(me: PeerDevice, router: ChannelRouter, engine: SyncEngine, membership: PeopleMembership, conversations: any Conversations, circle: Circle, people: People, hub: EventHub, directory: FriendDirectory, addresses: FriendAddresses, strangers: Strangers, timing: LiveTiming = LiveTiming(), relays: SharedRelays = SharedRelays(), callPeople: Int = Limits.callPeople, now: @escaping @Sendable () -> UInt64, ring: @escaping @Sendable (PeerDevice) async -> Void) {
        board = StatusBoard(me: me, network: router.network(for: [StatusItem.channel]), circle: circle)
        presences = Presences(me: me, board: board, engine: engine, circle: circle, hub: hub, directory: directory, people: people, now: now)
        channels = LiveChannels(me: me, network: router.network(for: [LiveFrame.channel, MediaFrame.channel]), circle: circle, timing: timing, relays: relays)
        rooms = FriendRooms(me: me, channels: channels, presences: presences, addresses: addresses, hub: hub)
        publicRooms = PublicRooms(strangers: strangers, hub: hub, timing: timing, now: now)
        calls = CallBoard(me: me, membership: membership, conversations: conversations, engine: engine, hub: hub, directory: directory, timing: timing, limit: callPeople, now: now, ring: ring) { [channels] in await channels.media(to: $0) }
        self.engine = engine
    }

    package func start() async throws(BurrowError) {
        await board.start()
        await channels.carry(calls)
        try await presences.start()
        try await calls.start()
        await channels.start()
    }

    package func close() async {
        await calls.close()
        await rooms.close()
        await publicRooms.close()
        await channels.close()
        await presences.close()
        await board.close()
    }

    package nonisolated var incomingChannels: AsyncStream<any Channel> { channels.incoming }

    package func openChannel(_ name: ChannelName, to peer: PeerDevice) async throws(BurrowError) -> any Channel {
        try await channels.open(name, to: peer)
    }

    package func openRoom(access: RoomAccess, guestLimit: Int?) async throws(BurrowError) -> any FriendRoom {
        try await rooms.open(access: access, guestLimit: guestLimit)
    }

    package func join(_ ticket: RoomTicket) async throws(BurrowError) -> any JoinedRoom {
        try await rooms.join(ticket)
    }

    package nonisolated func publicRooms(in topics: [RoomTopic]) -> AsyncStream<[PublicRoom]> {
        publicRooms.list(in: topics)
    }

    package func openPublicRoom(topics: [RoomTopic], details: Data, guestLimit: Int?) async throws(BurrowError) -> any PublicRoomHost {
        try await publicRooms.open(topics: topics, details: details, guestLimit: guestLimit)
    }

    package func join(_ room: PublicRoom) async throws(BurrowError) -> any JoinedRoom {
        try await publicRooms.join(room)
    }

    package func setActivity(_ payload: Data?) async throws(BurrowError) {
        if let payload, payload.count > Limits.activityBytes { throw .tooLarge(limit: Limits.activityBytes) }
        await presences.setActivity(payload)
    }

    package func setHiddenFromFriends(_ hidden: Bool) async throws(BurrowError) {
        try await presences.setHidden(hidden)
    }

    package func publish(_ value: Data?, key: String, as kind: KindName) async throws(BurrowError) {
        guard let descriptor = await engine.descriptor(of: kind) else { throw .unregisteredKind(kind) }
        guard case .status(let readers, let expiry) = descriptor.category else { throw .wrongCategory(kind) }
        let limit = min(descriptor.maximumBytes, StatusItem.valueLimit)
        if let value, value.count > limit { throw .tooLarge(limit: limit) }
        let lifetime = min(expiry, .milliseconds(Int64(StatusItem.longestTTL)))
        await board.publish(value, at: StatusSlot(kind: kind, key: key), readers: readers, lifetime: lifetime)
    }

    package nonisolated func entries(of kind: KindName) -> AsyncStream<[StatusEntry<Data>]> {
        let (stream, continuation) = AsyncStream<[StatusEntry<Data>]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let board = board
        let task = Task {
            let changes = await board.watch()
            continuation.yield(await board.entries(of: kind))
            for await change in changes where change.kinds.contains(kind) {
                continuation.yield(await board.entries(of: kind))
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
