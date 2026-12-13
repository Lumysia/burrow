import BurrowCore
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

final class FriendsWorld: Sendable {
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
        let circle: Circle
        let talk: FriendTalk
        let engine: SyncEngine
        let directory: FriendDirectory
        let events: AsyncStream<BurrowEvent>
        let world: FriendsWorld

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

    static let schemas = [SyncTables.schema, DeviceBook.schema, EndBook.schema, OpeningKeys.schema, LocalPerson.schema, People.requestSchema, ToldBook.schema]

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

    func node(_ person: LocalPerson, list: SignedDeviceList) async throws -> Node {
        let peer = person.peer
        let secrets = MemorySecrets()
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
        let directory = await MainActor.run { FriendDirectory(me: peer.person) }
        let clock = HybridClock(device: peer.device) { [self] in now }
        let local = LocalDevice(peer: peer, signer: person.signer)
        let router = ChannelRouter(network.node(for: peer))
        let engine = SyncEngine(me: local, store: store, membership: membership, network: router.network(for: [SyncFrame.channel]), clock: clock, hub: hub, history: history)
        let people = People(person: person, secrets: secrets, book: book, ends: ends, opening: opening, engine: engine, membership: membership, hub: hub, devices: devices) { [self] in now }
        let circle = Circle(people: people, engine: engine, membership: membership, hub: hub, directory: directory) { [self] in now }
        let talk = FriendTalk(circle: circle, people: people, network: router.network(for: [FriendFrame.channel]), told: ToldBook(store: store))
        router.start()
        await engine.start()
        try await people.start()
        try await circle.start()
        await talk.start()
        let node = Node(peer: peer, people: people, circle: circle, talk: talk, engine: engine, directory: directory, events: events, world: self)
        nodes.withLock { $0.append(node) }
        try await meet(nodes.withLock { $0 })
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
        try await other.circle.move(one.peer.person, to: .friend)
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
