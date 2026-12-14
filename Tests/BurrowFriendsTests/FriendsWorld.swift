import BurrowCore
import BurrowNetwork
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestSupport
import Foundation
import Synchronization
import Testing

final class MemorySecrets: SecretStore {
    private let values = Mutex<[String: Data]>([:])

    func read(_ name: String) throws(SecretError) -> Data? { values.withLock { $0[name] } }
    func write(_ secret: Data, as name: String) throws(SecretError) { values.withLock { $0[name] = secret } }
    func delete(_ name: String) throws(SecretError) { _ = values.withLock { $0.removeValue(forKey: name) } }
}

final class MemoryBoards: FindingBoards {
    private let records = Mutex<[Data: BoardRecord]>([:])
    private let reachable = Mutex(true)

    func setReachable(_ on: Bool) { reachable.withLock { $0 = on } }

    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError) {
        records.withLock { records in
            if (records[slot.secret]?.sequence ?? .min) < sequence { records[slot.secret] = BoardRecord(sequence: sequence, value: value) }
        }
    }

    func get(_ slot: BoardSlot) async -> [BoardRecord] {
        guard reachable.withLock({ $0 }) else { return [] }
        return records.withLock { $0[slot.secret] }.map { [$0] } ?? []
    }
}

final class MemoryLan: Sendable {
    private let state = Mutex<(entries: [UUID: [LocalEntry]], watchers: [UUID: AsyncStream<LocalEntry>.Continuation])>(([:], [:]))

    final class Node: LocalNetwork {
        let id = UUID()
        let lan: MemoryLan

        init(_ lan: MemoryLan) { self.lan = lan }

        func announce(_ entries: [LocalEntry]) async {
            let watchers = lan.state.withLock { state in
                state.entries[id] = entries
                return Array(state.watchers.values)
            }
            for watcher in watchers { for entry in entries { watcher.yield(entry) } }
        }

        func found() -> AsyncStream<LocalEntry> {
            let (stream, continuation) = AsyncStream<LocalEntry>.makeStream()
            let existing = lan.state.withLock { state in
                state.watchers[UUID()] = continuation
                return state.entries.values.flatMap { $0 }
            }
            for entry in existing { continuation.yield(entry) }
            return stream
        }

        func stop() async { lan.state.withLock { _ = $0.entries.removeValue(forKey: id) } }
    }
}

struct FixedAddress: AddressSource {
    let address: DeviceAddress

    func addressChanged(from known: DeviceAddress, within limit: Duration) async -> DeviceAddress {
        try? await Task.sleep(for: limit)
        return address
    }
}

struct Live: Sendable {
    let store: Store
    let secrets: MemorySecrets
    let boards: any FindingBoards
    let wiring: @Sendable (LocalDevice, PeopleDirectory, FriendAddresses) async throws -> any Network
}

final class FriendsWorld: Sendable {
    let network = MemoryNetwork()
    let boards = MemoryBoards()
    let lan = MemoryLan()
    private let clock = Mutex<UInt64>(1_800_000_000_000)
    private let nodes = Mutex<[Node]>([])
    private let live: Bool
    private let meets: Bool

    init(live: Bool = false, meets: Bool = true) {
        self.live = live
        self.meets = meets
    }

    var now: UInt64 { live ? UInt64(Date().timeIntervalSince1970 * 1000) : clock.withLock { $0 } }

    func advance(seconds: UInt64) {
        clock.withLock { $0 += seconds * 1000 }
    }

    func advance(days: UInt64) {
        clock.withLock { $0 += days * 86_400_000 }
    }

    func resolver(for node: Node) async -> FriendAddresses {
        let fresh = FriendAddresses(me: node.peer, boards: boards) { [self] in now }
        await fresh.attach(node.circle)
        return fresh
    }

    struct Node: Sendable {
        let peer: PeerDevice
        let people: People
        let circle: Circle
        let talk: FriendTalk
        let addresses: FriendAddresses
        let area: FriendsArea
        let engine: SyncEngine
        let directory: FriendDirectory
        let events: AsyncStream<BurrowEvent>
        let world: FriendsWorld
        let network: any Network
        let router: ChannelRouter

        func close() async {
            await talk.close()
            await addresses.close()
            await circle.close()
            await people.close()
            await engine.close()
            if let network = network as? IrohNetwork { await network.close() }
        }

        func setOnline(_ online: Bool) async {
            await world.network.setOnline(online, peer)
            if online {
                await engine.catchUp()
                await talk.catchUp()
            }
        }

        func invite(uses: Int? = nil) async throws -> InviteLink {
            let (ticket, _) = try await circle.makeInvite(uses: uses, validFor: .seconds(3600))
            return InviteLink(person: peer.person, ticket: ticket, device: peer.device, address: nil)
        }

        func list() async throws -> SignedDeviceList {
            try #require(try people.book.current(of: peer.person))
        }

        func relation(of person: PersonID) async -> Relation? {
            await MainActor.run { directory.person(person)?.relation }
        }

        func name(of person: PersonID) async -> String? {
            await MainActor.run { directory.person(person)?.profile.name }
        }
    }

    static let schemas = [SyncTables.schema, DeviceBook.schema, EndBook.schema, OpeningKeys.schema, LocalPerson.schema, People.requestSchema]

    func person(named name: String) async throws -> Node {
        let created = try LocalPerson.create(at: now)
        let node = try await node(created.person, list: created.list)
        try await node.people.setProfile(Profile(name: name))
        return node
    }

    func device(of keeper: Node) async throws -> Node {
        let person = LocalPerson(person: keeper.peer.person, signer: .generate(), root: nil)
        try await keeper.people.add(person.listed)
        return try await node(person, list: try await keeper.list())
    }

    func node(_ person: LocalPerson, list: SignedDeviceList?, live: Live? = nil) async throws -> Node {
        let peer = person.peer
        let secrets = live?.secrets ?? MemorySecrets()
        let store = try live?.store ?? Store.inMemory(schemas: Self.schemas)
        if let list { try person.save(list, in: store, secrets: secrets) }
        let book = DeviceBook(store: store)
        let ends = EndBook(store: store)
        let opening = OpeningKeys(store: store, secrets: secrets)
        let membership = PeopleMembership(me: peer, book: book, ends: ends, opening: opening, records: RecordReader()) { [self] in now }
        let hub = EventHub()
        let events = hub.subscribe()
        let history = await MainActor.run { HistoryStatus() }
        let devices = await MainActor.run { DeviceList() }
        let directory = await MainActor.run { FriendDirectory(me: peer.person) }
        let clock = HybridClock(device: peer.device) { [self] in now }
        let local = LocalDevice(peer: peer, signer: person.signer)
        let addresses = FriendAddresses(me: peer, boards: live?.boards ?? boards, lan: live == nil ? MemoryLan.Node(lan) : nil) { [self] in now }
        let directory2 = PeopleDirectory(book: book, me: peer.person)
        let base: any Network = try await live?.wiring(local, directory2, addresses) ?? network.node(for: peer)
        let router = ChannelRouter(base)
        let engine = SyncEngine(me: local, store: store, membership: membership, network: router.network(for: [SyncFrame.channel]), clock: clock, hub: hub, history: history)
        let people = People(person: person, secrets: secrets, book: book, ends: ends, opening: opening, engine: engine, membership: membership, hub: hub, devices: devices) { [self] in now }
        let circle = Circle(people: people, engine: engine, membership: membership, hub: hub, directory: directory) { [self] in now }
        let talk = FriendTalk(circle: circle, people: people, network: router.network(for: [FriendFrame.channel]), addresses: addresses)
        router.start()
        await engine.start()
        try await people.start()
        try await circle.start()
        await talk.start()
        await addresses.attach(circle)
        directory2.attach(people)
        await addresses.publish(from: (base as? any AddressSource) ?? FixedAddress(address: DeviceAddress(endpoint: peer.device.bytes, relays: ["https://relay.example.org/"], direct: [])))
        let area = FriendsArea(circle: circle, talk: talk, addresses: addresses)
        let node = Node(peer: peer, people: people, circle: circle, talk: talk, addresses: addresses, area: area, engine: engine, directory: directory, events: events, world: self, network: base, router: router)
        if live == nil {
            nodes.withLock { $0.append(node) }
            if meets { try await meet(nodes.withLock { $0 }) }
        }
        return node
    }

    func meet(_ nodes: [Node]) async throws {
        for node in nodes {
            let credential = try Wire.encode(try await node.list())
            for other in nodes where other.peer != node.peer {
                _ = await other.people.admits(node.peer, signer: SigningKey.generate().verifyingKey, credential: credential)
            }
        }
    }

    func befriend(_ one: Node, _ other: Node) async throws {
        try await one.talk.sendRequest(to: try await one.talk.lookUp(try await other.invite()))
        #expect(try await eventually { await other.relation(of: one.peer.person) == .requestReceived })
        try await other.area.accept(one.peer.person)
        #expect(try await eventually { await one.relation(of: other.peer.person) == .friend })
    }
}

func eventually(_ timeout: Duration = .seconds(10), _ condition: @Sendable () async throws -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return try await condition()
}
