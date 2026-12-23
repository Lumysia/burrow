import BurrowCore
import BurrowTestSupport
import Foundation
import Synchronization
@testable import BurrowSync

final class World: Sendable {
    struct Member: Sendable {
        let peer: PeerDevice
        let key: SigningKey
        let receiving = OpeningKey.generate()
        var lastSequences: [LogScope: UInt64]?
        var ends: [LogScope: LogEnd] = [:]
        var receivingKeyIsStale = false
    }

    struct State: Sendable {
        var members: [DeviceID: Member] = [:]
        var friendships: Set<[PersonID]> = []
        var skew: [DeviceID: UInt64] = [:]
        var held: [DeviceID: [HeldList]] = [:]
        var taken: [DeviceID: [Data]] = [:]
        var now: UInt64 = 1_800_000_000_000
    }

    let network = MemoryNetwork()
    let state = Mutex(State())

    func person() -> PersonID { .random() }

    func befriend(_ first: PersonID, _ second: PersonID) {
        _ = state.withLock { $0.friendships.insert([first, second].sorted()) }
    }

    func unfriend(_ first: PersonID, _ second: PersonID) {
        _ = state.withLock { $0.friendships.remove([first, second].sorted()) }
    }

    func advance(days: Double) {
        state.withLock { $0.now = UInt64(Int64($0.now) + Int64(days * 86_400_000)) }
    }

    func setSkew(_ device: Device, days: Double) {
        state.withLock { $0.skew[device.peer.device] = UInt64(days * 86_400_000) }
    }

    func device(of person: PersonID) async throws -> Device {
        let peer = PeerDevice(person: person, device: .random())
        let key = SigningKey.generate()
        state.withLock { $0.members[peer.device] = Member(peer: peer, key: key, lastSequences: nil) }
        return try await device(peer, key: key, store: Store.inMemory(schemas: [SyncTables.schema, StrayEntries.schema]))
    }

    func join(_ peer: PeerDevice, key: SigningKey, network: any Network, store: Store? = nil) async throws -> Device {
        state.withLock { state in
            if state.members[peer.device] == nil { state.members[peer.device] = Member(peer: peer, key: key, lastSequences: nil) }
        }
        return try await device(peer, key: key, store: store ?? Store.inMemory(schemas: [SyncTables.schema, StrayEntries.schema]), network: network)
    }

    func device(_ peer: PeerDevice, key: SigningKey, store: Store, network node: (any Network)? = nil) async throws -> Device {
        let history = await MainActor.run { HistoryStatus() }
        let clock = HybridClock(device: peer.device) { [self] in self.state.withLock { $0.now + ($0.skew[peer.device] ?? 0) } }
        let engine = SyncEngine(
            me: LocalDevice(peer: peer, signer: key), store: store, membership: WorldMembership(world: self, me: peer),
            network: node ?? network.node(for: peer), clock: clock, hub: EventHub(), history: history
        )
        await engine.start()
        return Device(peer: peer, key: key, store: store, engine: engine, history: history, world: self)
    }

    func remove(_ device: Device, pinned: [LogScope: UInt64], ends: [LogScope: LogEnd] = [:]) {
        state.withLock { state in
            state.members[device.peer.device]?.lastSequences = pinned
            state.members[device.peer.device]?.ends = ends
        }
    }

    fileprivate func scopes(of person: PersonID) -> [LogScope] {
        state.withLock { state in
            [.own(person)] + state.friendships.filter { $0.contains(person) }.map { .pair($0[0], $0[1]) }.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        }
    }

    func devices(in scope: LogScope) -> [ScopeDevice] {
        let people: Set<PersonID> = switch scope {
        case .own(let person): [person]
        case .pair(let first, let second): [first, second]
        case .group, .roster: []
        }
        return state.withLock { state in
            state.members.values.filter { people.contains($0.peer.person) }.map { member in
                ScopeDevice(peer: member.peer, verifyingKey: member.key.verifyingKey, standing: member.lastSequences.map { .removed(through: $0[scope], end: member.ends[scope]) } ?? .active)
            }
        }
    }
}

struct WorldMembership: Membership {
    let world: World
    let me: PeerDevice

    func scopes() async -> [LogScope] { world.scopes(of: me.person) }

    func devices(in scope: LogScope) async -> [ScopeDevice] { world.devices(in: scope) }

    func owner(of device: DeviceID) async -> PersonID? { world.state.withLock { $0.members[device]?.peer.person } }

    func scopes(sharedWith person: PersonID) async -> [LogScope] {
        person == me.person ? world.scopes(of: person) : world.scopes(of: me.person).filter { $0 == LogScope(.pair(person), me: me.person) }
    }

    func scopes(for readers: Readers) async -> [LogScope] {
        readers == .own ? [.own(me.person)] : world.scopes(of: me.person)
    }

    func basis(of scope: LogScope) async -> Digest? { nil }

    func lists() async -> [HeldList] { world.state.withLock { $0.held[me.device] ?? [] } }

    func take(list bytes: Data) async { world.state.withLock { $0.taken[me.device, default: []].append(bytes) } }

    func sealingKey(of device: PeerDevice) async -> SealingKey? {
        world.state.withLock { state in state.members[device.device].flatMap { $0.receivingKeyIsStale ? nil : $0.receiving.sealingKey } }
    }

    func openingKey(for id: Digest) async throws(BurrowError) -> OpeningKey? {
        world.state.withLock { state in state.members[me.device].map(\.receiving).flatMap { $0.sealingKey.digest == id ? $0 : nil } }
    }
}

struct Device: Sendable {
    let peer: PeerDevice
    let key: SigningKey
    let store: Store
    let engine: SyncEngine
    let history: HistoryStatus
    let world: World

    var data: AppData { AppData(records: engine, statuses: NoStatuses()) }

    func setOnline(_ online: Bool) async {
        await world.network.setOnline(online, peer)
        if online { await engine.catchUp() }
    }

    func restarted() async throws -> Device {
        await engine.close()
        return try await world.device(peer, key: key, store: store, network: world.network.restart(peer))
    }

    @MainActor func gaps() -> [HistoryGap] { history.gaps }
}

struct NoStatuses: StatusEngine {
    func publish(_ value: Data?, key: String, as kind: KindName) async throws(BurrowError) { throw .wrongCategory(kind) }
    func entries(of kind: KindName) -> AsyncStream<[StatusEntry<Data>]> { AsyncStream { $0.finish() } }
}

extension LogScope {
    var sortKey: Data { try! Wire.encode(self) }
}

func eventually(_ timeout: Duration = .seconds(5), _ condition: @Sendable () async throws -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return try await condition()
}

extension Device {
    func held(in scope: LogScope, by author: Device? = nil) async throws -> [SignedEntry] {
        try await engine.database { db in
            try db.authors(in: scope).filter { author == nil || $0 == author?.peer.device }.flatMap { author in
                try db.entries(scope, author, after: 0, through: try db.log(scope, author).contiguous)
            }
        }
    }

    func deliver(_ entries: [SignedEntry]) async throws {
        _ = await engine.receive(entries)
    }

    func recordState(_ kind: KindName, _ rule: MergeRule, in scope: LogScope, of person: PersonID) async throws -> RecordState {
        try await engine.database { db in try Records.state(of: RecordSlot(kind: kind, rule: rule, scope: scope, person: person), db) }
    }
}
