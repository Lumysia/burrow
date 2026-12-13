import BurrowCore
import Foundation

extension FakeBurrow: Live {
    public nonisolated var incomingChannels: AsyncStream<any Channel> { incoming.stream }

    public func setActivity(_ activity: Activity?) async throws(BurrowError) {
        if let activity, activity.payload.count > Limits.activityBytes { throw .tooLarge(limit: Limits.activityBytes) }
        self.activity = activity
    }

    public func setHiddenFromFriends(_ hidden: Bool) async throws(BurrowError) {
        hiddenFromFriends = hidden
    }

    public func openChannel(_ name: ChannelName, to peer: PeerDevice) async throws(BurrowError) -> any Channel {
        guard peer.person == me || directory.person(peer.person)?.presence.isOnline == true else { throw .unreachable }
        return LoopbackChannel(name: name, peer: peer)
    }

    public func openRoom() async throws(BurrowError) -> any HostedRoom {
        let room = FakeRoom(host: PeerDevice(person: me, device: thisDevice), hub: hub)
        rooms[room.id] = room
        return room
    }

    public func join(_ ticket: RoomTicket) async throws(BurrowError) -> any JoinedRoom {
        guard let room = rooms.values.first(where: { $0.ticket == ticket }) else { throw .notFound }
        return FakeJoinedRoom(id: room.id, host: room.host, channel: LoopbackChannel(name: "room", peer: room.host))
    }
}

extension FakeBurrow: NetworkControl {
    public func settings() async -> NetworkSettings { networkSettings }

    public func update(_ settings: NetworkSettings) async throws(BurrowError) {
        guard !settings.relays.isEmpty else { throw .invalid }
        networkSettings = settings
    }

    public func check() async -> NetworkReport {
        NetworkReport(
            items: networkSettings.relays.map { NetworkReport.Item(name: $0.url.host() ?? $0.url.absoluteString, health: .working) }
                + [NetworkReport.Item(name: "Mainline DHT", health: networkSettings.mainlineDHT ? .working : .off)],
            peers: [:]
        )
    }
}

extension FakeBurrow: Lifecycle {
    public func catchUp() async {}

    public func close() async {
        for room in rooms.values { await room.close() }
        incoming.continuation.finish()
    }
}

extension FakeBurrow: RecordEngine {
    package func register(_ kinds: [KindDescriptor]) async throws(BurrowError) {
        for kind in kinds {
            if let existing = self.kinds[kind.name], existing != kind { throw .invalid }
            self.kinds[kind.name] = kind
        }
    }

    package func apply(_ operation: RecordOperation, to kind: KindName) async throws(BurrowError) {
        guard let descriptor = kinds[kind] else { throw .unregisteredKind(kind) }
        guard case .record(let rule, _) = descriptor.category else { throw .wrongCategory(kind) }
        let state = records[kind] ?? Self.empty(rule)
        switch (state, operation) {
        case (.latest(var values), .set(let key, let value)):
            values[key] = value
            records[kind] = .latest(values)
        case (.set(var elements), .insert(let element)):
            elements.insert(element)
            records[kind] = .set(elements)
        case (.set(var elements), .remove(let element)) where rule == .addRemoveSet:
            elements.remove(element)
            records[kind] = .set(elements)
        case (.perDevice(var values), .setOwn(let value)):
            values[thisDevice] = value
            records[kind] = .perDevice(values)
        case (.maximum(var values), .raise(let key, let value)):
            values[key] = max(values[key] ?? 0, value)
            records[kind] = .maximum(values)
        default:
            throw .wrongCategory(kind)
        }
        let current = records[kind] ?? state
        for watcher in recordWatchers[kind, default: [:]].values { watcher.yield(current) }
        hub.publish(.recordsChanged(kind))
    }

    package func state(of kind: KindName) async throws(BurrowError) -> RecordState {
        guard let descriptor = kinds[kind] else { throw .unregisteredKind(kind) }
        guard case .record(let rule, _) = descriptor.category else { throw .wrongCategory(kind) }
        return records[kind] ?? Self.empty(rule)
    }

    package nonisolated func changes(of kind: KindName) -> AsyncStream<RecordState> {
        let (stream, continuation) = AsyncStream<RecordState>.makeStream()
        let id = UUID()
        Task { @MainActor [weak self] in
            guard let self else { return continuation.finish() }
            recordWatchers[kind, default: [:]][id] = continuation
            if let current = try? await state(of: kind) { continuation.yield(current) }
        }
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.recordWatchers[kind]?[id] = nil }
        }
        return stream
    }

    private static func empty(_ rule: MergeRule) -> RecordState {
        switch rule {
        case .latestPerKey: .latest([:])
        case .addRemoveSet, .growOnlySet: .set([])
        case .perDevice: .perDevice([:])
        case .maximum: .maximum([:])
        }
    }
}

extension FakeBurrow: StatusEngine {
    package func publish(_ value: Data?, key: String, as kind: KindName) async throws(BurrowError) {
        guard let descriptor = kinds[kind] else { throw .unregisteredKind(kind) }
        guard case .status = descriptor.category else { throw .wrongCategory(kind) }
        setStatus(value, key: key, of: kind, from: PeerDevice(person: me, device: thisDevice))
    }

    package nonisolated func entries(of kind: KindName) -> AsyncStream<[StatusEntry<Data>]> {
        let (stream, continuation) = AsyncStream<[StatusEntry<Data>]>.makeStream()
        let id = UUID()
        Task { @MainActor [weak self] in
            guard let self else { return continuation.finish() }
            statusWatchers[kind, default: [:]][id] = continuation
            continuation.yield(Array(statuses[kind, default: [:]].values))
        }
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.statusWatchers[kind]?[id] = nil }
        }
        return stream
    }
}
