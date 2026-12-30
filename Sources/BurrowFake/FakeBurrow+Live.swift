import BurrowCore
import Foundation

extension FakeBurrow: Live {
    public nonisolated var incomingChannels: AsyncStream<any Channel> { incoming.stream }

    public func setActivity(_ payload: Data?) async throws(BurrowError) {
        if let payload, payload.count > Limits.activityBytes { throw .tooLarge(limit: Limits.activityBytes) }
        activity = payload
    }

    public func setHiddenFromFriends(_ hidden: Bool) async throws(BurrowError) {
        hiddenFromFriends = hidden
    }

    public func openChannel(_ name: ChannelName, to peer: PeerDevice) async throws(BurrowError) -> any Channel {
        guard peer.person == me || directory.person(peer.person)?.presence.isOnline == true else { throw .unreachable }
        return LoopbackChannel(name: name, peer: peer)
    }

    public func openRoom(access: RoomAccess, guestLimit: Int?) async throws(BurrowError) -> any FriendRoom {
        let room = try FakeRoom(id: .random(), host: PeerDevice(person: me, device: thisDevice), owner: self, access: access, guestLimit: guestLimit, listing: nil)
        rooms[room.id] = room
        return room
    }

    public func join(_ ticket: RoomTicket) async throws(BurrowError) -> any JoinedRoom {
        guard !ticket.bytes.isEmpty, !retiredTickets.contains(ticket) else { throw .notAllowed }
        guard let room = rooms.values.first(where: { $0.ticket == ticket }) else {
            return FakeJoinedRoom(id: .random(), host: PeerDevice(person: .random(), device: .random()), guest: PeerDevice(person: me, device: thisDevice))
        }
        let guest = PeerDevice(person: me, device: .random())
        let outlet = try await room.enter(guest)
        return FakeJoinedRoom(id: room.id, host: room.host, guest: guest, room: room, outlet: outlet)
    }

    public nonisolated func publicRooms(in topics: [RoomTopic]) -> AsyncStream<[PublicRoom]> {
        let (stream, continuation) = AsyncStream<[PublicRoom]>.makeStream()
        let id = UUID()
        Task { @MainActor [weak self] in
            guard let self else { return continuation.finish() }
            listingWatchers[id] = (topics, continuation)
            continuation.yield(listings(in: topics))
        }
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.listingWatchers[id] = nil }
        }
        return stream
    }

    public func openPublicRoom(topics: [RoomTopic], details: Data, guestLimit: Int?) async throws(BurrowError) -> any PublicRoomHost {
        guard details.count <= Limits.roomDetailsBytes else { throw .tooLarge(limit: Limits.roomDetailsBytes) }
        let listing = PublicRoom(id: .random(), topics: topics, details: details, guests: 0, guestLimit: guestLimit, expires: Date().addingTimeInterval(600), ticket: RoomTicket(bytes: Randomness.bytes(48)))
        let room = try FakeRoom(id: listing.id, host: PeerDevice(person: .random(), device: .random()), owner: self, access: .inviteOnly, guestLimit: guestLimit, listing: listing)
        rooms[room.id] = room
        list(listing)
        return room
    }

    public func join(_ room: PublicRoom) async throws(BurrowError) -> any JoinedRoom {
        guard let current = listings.first(where: { $0.id == room.id }) else { throw .notFound }
        if let limit = current.guestLimit, current.guests >= limit { throw .full }
        return FakeJoinedRoom(id: room.id, host: PeerDevice(person: .random(), device: .random()), guest: PeerDevice(person: .random(), device: .random()))
    }

    func listings(in topics: [RoomTopic]) -> [PublicRoom] {
        listings.filter { listing in listing.expires > Date() && !Set(listing.topics).isDisjoint(with: topics) }
    }

    func list(_ listing: PublicRoom?, removing id: RoomID? = nil) {
        listings.removeAll { $0.id == listing?.id || $0.id == id }
        if let listing { listings.append(listing) }
        for watcher in listingWatchers.values { watcher.continuation.yield(listings(in: watcher.topics)) }
    }
}

extension FakeBurrow: NetworkControl {
    public func settings() async -> NetworkSettings {
        NetworkSettings(
            options: networkOptions,
            servers: Dictionary(uniqueKeysWithValues: servers.map { list, entries in (list, entries.map { Server(url: $0.url, isDefault: $0.isDefault, hasToken: serverTokens[list]?[$0.url] != nil) }) }),
            mailAddress: networkOptions.mail ? mailAddress : nil
        )
    }

    public func update(_ options: NetworkOptions) async throws(BurrowError) {
        try Bell.check(options.bells, heldBy: options.bellHolders)
        networkOptions = options
    }

    public func bellReader() async throws(BurrowError) -> BellReader {
        BellReader(secrets: [bellSecret], friends: directory.friends.map(\.id))
    }

    public func ringOwnDevices(for ring: OwnRing) async {
        ownRings.append(ring)
    }

    public func probe(_ url: URL, for list: ServerList, token: String?) async -> ProbeResult {
        guard let scheme = url.scheme, Self.schemes(list).contains(scheme), url.host() != nil else { return .unreachable("not a \(list.rawValue) address") }
        return .reachable(latency: .milliseconds(40))
    }

    public func add(_ url: URL, to list: ServerList, token: String?) async throws(BurrowError) {
        guard case .reachable = await probe(url, for: list, token: token) else { throw .invalid }
        guard !servers[list, default: []].contains(where: { $0.url == url }) else { return }
        servers[list, default: []].append(Server(url: url, isDefault: false))
        serverTokens[list, default: [:]][url] = token
    }

    public func remove(_ url: URL, from list: ServerList) async throws(BurrowError) {
        guard servers[list, default: []].contains(where: { $0.url == url }) else { throw .notFound }
        if list == .relays, servers[list, default: []].count == 1 { throw .notAllowed }
        servers[list]?.removeAll { $0.url == url }
        serverTokens[list]?[url] = nil
    }

    public func restoreDefaults(_ list: ServerList) async throws(BurrowError) {
        serverTokens[list] = nil
        servers[list] = Self.defaultServers[list]
    }

    public func replaceMailAccount() async throws(BurrowError) -> String {
        guard networkOptions.mail else { throw .notAllowed }
        let address = "\(Randomness.bytes(4).hex)@chatmail.example.net"
        mailAddress = address
        return address
    }

    public nonisolated func health() -> AsyncStream<[ServerHealth]> {
        let (health, show) = AsyncStream<[ServerHealth]>.makeStream()
        Task {
            show.yield(await serverHealth)
            show.finish()
        }
        return health
    }

    public func check() async -> NetworkReport {
        NetworkReport(
            servers: serverHealth,
            dhtNodes: networkOptions.mainlineDHT && !networkOptions.relayOnly ? 120 : nil,
            directPaths: networkOptions.relayOnly ? nil : NetworkReport.DirectPaths(ipv4: true, ipv6: false, portVaries: false),
            localAccess: networkOptions.localDiscovery && !networkOptions.relayOnly ? .allowed : .off,
            isRelayOnly: networkOptions.relayOnly
        )
    }

    private var serverHealth: [ServerHealth] {
        ServerList.allCases.flatMap { list in
            servers[list, default: []].enumerated().map { index, server in
                let isHome = list == .relays && index == 0
                let isUnreachable = unreachableServers.contains(server.url)
                let state: ServerHealth.State = isUnreachable ? .unreachable : isHome || list == .nostrRelays ? .connected : .reachable
                return ServerHealth(list: list, url: server.url, state: state, latency: isUnreachable ? nil : .milliseconds(40), isHome: isHome && !isUnreachable)
            }
        }
    }

    private static func schemes(_ list: ServerList) -> Set<String> {
        switch list {
        case .relays, .pkarrRelays: ["https"]
        case .nostrRelays: ["wss"]
        }
    }
}

extension FakeBurrow: Lifecycle {
    public func catchUp() async {}

    package func handOver(within limit: Duration) async {}

    package func settled(within limit: Duration) async -> Bool { true }

    public func close() async {
        for room in rooms.values { await room.close() }
        incoming.continuation.finish()
        try? FileManager.default.removeItem(at: copiedFiles)
    }
}

extension FakeBurrow: RecordEngine {
    package func register(_ kinds: [KindDescriptor]) async throws(BurrowError) {
        for kind in kinds {
            if let existing = self.kinds[kind.name], existing != kind { throw .invalid }
            guard kind.maximumBytes > 0 else { throw .invalid }
        }
        for kind in kinds { self.kinds[kind.name] = kind }
        for (scope, stored) in messages {
            for message in stored where isReadByApp(message) { views[scope]?.forget(message.id) }
            refresh(scope)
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

    package func state(of kind: KindName, by person: PersonID) async throws(BurrowError) -> RecordState {
        let own = try await state(of: kind)
        guard person != me else { return own }
        guard case .record(let rule, _) = kinds[kind]?.category else { throw .wrongCategory(kind) }
        return sharedRecords[kind]?[person] ?? Self.empty(rule)
    }

    package nonisolated func changes(ofOthers kind: KindName) -> AsyncStream<PersonID> {
        let (stream, continuation) = AsyncStream<PersonID>.makeStream()
        let id = UUID()
        Task { @MainActor [weak self] in
            guard let self else { return continuation.finish() }
            sharedWatchers[kind, default: [:]][id] = continuation
        }
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.sharedWatchers[kind]?[id] = nil }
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
