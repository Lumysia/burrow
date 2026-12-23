import BurrowCore
@testable import BurrowSync
import BurrowTestSupport
import Foundation
import Synchronization
import Testing
@testable import BurrowPeople

final class MemorySecrets: SecretStore {
    private let values = Mutex<[String: Data]>([:])

    func read(_ name: String) throws(SecretError) -> Data? { values.withLock { $0[name] } }
    func write(_ secret: Data, as name: String) throws(SecretError) { values.withLock { $0[name] = secret } }
    func delete(_ name: String) throws(SecretError) { _ = values.withLock { $0.removeValue(forKey: name) } }
    func deleteAll() throws(SecretError) { values.withLock { $0 = [:] } }
}

final class PeopleWorld: Sendable {
    let network = MemoryNetwork()
    private let clock = Mutex<UInt64>(1_800_000_000_000)
    private let nodes = Mutex<[Node]>([])

    var now: UInt64 { clock.withLock { $0 } }

    func advance(days: UInt64) {
        clock.withLock { $0 += days * 86_400_000 }
    }

    struct Node: Sendable {
        let peer: PeerDevice
        let people: People
        let engine: SyncEngine
        let membership: PeopleMembership
        let devices: DeviceList
        let secrets: MemorySecrets
        let network: any Network
        let events: AsyncStream<BurrowEvent>
        let world: PeopleWorld

        func setOnline(_ online: Bool) async {
            await world.network.setOnline(online, peer)
            if online { await engine.catchUp() }
        }

        func labels() async throws -> [DeviceID: String] {
            guard case .latest(let values) = try await engine.state(of: PeopleKinds.deviceLabel.name) else { return [:] }
            return Dictionary(uniqueKeysWithValues: values.compactMap { key, value in
                guard let id = try? DeviceID(bytes: key), let label = try? Wire.decode(DeviceLabel.self, from: value, limit: 1024) else { return nil }
                return (id, label.name)
            })
        }

        func list() async throws -> SignedDeviceList {
            try #require(try people.book.current(of: peer.person))
        }
    }

    func founder(named name: String) async throws -> Node {
        let created = try LocalPerson.create(at: now)
        let node = try await node(created.person, list: created.list)
        try await node.people.rename(node.peer.device, to: name, color: nil)
        return node
    }

    func joining(_ keeper: Node, named name: String) async throws -> Node {
        let person = LocalPerson(person: keeper.peer.person, signer: .generate(), root: nil)
        try await keeper.people.add(person.listed)
        let list = try await keeper.list()
        for other in nodes.withLock({ $0 }) where other.peer.person == keeper.peer.person {
            try await other.people.learn(list)
        }
        let node = try await node(person, list: list)
        try await node.people.rename(node.peer.device, to: name, color: nil)
        return node
    }

    static let schemas = [SyncTables.schema, StrayEntries.schema, DeviceBook.schema, EndBook.schema, EndBook.headSchema, OpeningKeys.schema, LocalPerson.schema, UnsavedPhrase.schema, People.requestSchema]

    typealias Wiring = @Sendable (LocalDevice, PeopleDirectory) async throws -> any Network

    func node(_ person: LocalPerson, list: SignedDeviceList, secrets: MemorySecrets = MemorySecrets(), on wiring: Wiring? = nil) async throws -> Node {
        let peer = person.peer
        let store = try Store.inMemory(schemas: Self.schemas)
        try person.save(list, in: store, secrets: secrets)
        let book = DeviceBook(store: store)
        let ends = EndBook(store: store)
        let opening = OpeningKeys(store: store, secrets: secrets)
        let membership = PeopleMembership(me: peer, book: book, ends: ends, opening: opening, records: RecordReader()) { [self] in now }
        let hub = EventHub()
        let events = hub.subscribe()
        let history = await MainActor.run { HistoryStatus() }
        let devices = await MainActor.run { DeviceList() }
        let clock = HybridClock(device: peer.device) { [self] in now }
        let local = LocalDevice(peer: peer, signer: person.signer)
        let directory = PeopleDirectory(book: book, me: peer.person)
        let linked: any Network = try await wiring?(local, directory) ?? network.node(for: peer)
        let engine = SyncEngine(me: local, store: store, membership: membership, network: linked, clock: clock, hub: hub, history: history)
        let people = People(person: person, secrets: secrets, book: book, ends: ends, opening: opening, engine: engine, membership: membership, hub: hub, devices: devices) { [self] in now }
        directory.attach(people)
        await engine.start()
        try await people.start()
        let node = Node(peer: peer, people: people, engine: engine, membership: membership, devices: devices, secrets: secrets, network: linked, events: events, world: self)
        nodes.withLock { $0.append(node) }
        return node
    }

    func meet(_ nodes: [Node]) async throws {
        for node in nodes {
            let credential = try Wire.encode(try await node.list())
            for other in nodes where other.peer != node.peer {
                _ = await other.people.admits(node.peer, signer: SigningKey.generate().verifyingKey, credential: credential)
            }
        }
        for node in nodes { await node.engine.catchUp() }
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
