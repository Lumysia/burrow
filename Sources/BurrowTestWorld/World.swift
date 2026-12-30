import BurrowCore
@testable import BurrowFriends
import BurrowNetwork
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestSupport
import Foundation
import Synchronization

package enum WorldError: Error {
    case timedOut(line: Int)
    case noList
}

package protocol WorldModule: Sendable {
    func start() async throws
    func close() async
}

package struct Wiring: Sendable {
    package let store: Store
    package let secrets: MemorySecrets
    package let boards: any FindingBoards
    package let network: @Sendable (LocalDevice, PeopleDirectory, FriendAddresses) async throws -> any Network

    package init(store: Store, secrets: MemorySecrets, boards: any FindingBoards, network: @escaping @Sendable (LocalDevice, PeopleDirectory, FriendAddresses) async throws -> any Network) {
        self.store = store
        self.secrets = secrets
        self.boards = boards
        self.network = network
    }
}

package struct NodeParts: Sendable {
    package let local: LocalDevice
    package let store: Store
    package let engine: SyncEngine
    package let people: People
    package let membership: PeopleMembership
    package let circle: Circle
    package let hub: EventHub
    package let directory: FriendDirectory
    package let router: ChannelRouter
    package let addresses: FriendAddresses
    package let boards: any FindingBoards
    package let network: any Network
    package let now: @Sendable () -> UInt64
}

package final class World: Sendable {
    package let network = MemoryNetwork()
    package let boards = MemoryBoards()
    package let lan = MemoryLan()
    package let schemas: [Schema]
    private let clock = Mutex<UInt64>(1_800_000_000_000)
    private let nodes = Mutex<[Node]>([])
    private let live: Bool
    private let meets: Bool
    private let module: (@Sendable (NodeParts) async throws -> any WorldModule)?

    package static let baseSchemas = [SyncTables.schema, StrayEntries.schema, DeviceBook.schema, EndBook.schema, EndBook.headSchema, OpeningKeys.schema, LocalPerson.schema, UnsavedPhrase.schema, People.requestSchema]

    package init(live: Bool = false, meets: Bool = true, schemas: [Schema] = [], module: (@Sendable (NodeParts) async throws -> any WorldModule)? = nil) {
        self.live = live
        self.meets = meets
        self.schemas = Self.baseSchemas + schemas
        self.module = module
    }

    package var now: UInt64 { live ? Date.now.milliseconds : clock.withLock { $0 } }

    package func advance(seconds: UInt64) {
        clock.withLock { $0 += seconds * 1000 }
    }

    package func advance(days: UInt64) {
        clock.withLock { $0 += days * 86_400_000 }
    }

    package func resolver(for node: Node) async -> FriendAddresses {
        let fresh = FriendAddresses(me: node.peer, boards: boards, headStart: .zero) { [self] in now }
        await fresh.attach(node.circle)
        return fresh
    }

    package struct Node: Sendable {
        package let peer: PeerDevice
        package let people: People
        package let circle: Circle
        package let talk: FriendTalk
        package let addresses: FriendAddresses
        package let area: FriendsArea
        package let engine: SyncEngine
        package let directory: FriendDirectory
        package let events: AsyncStream<BurrowEvent>
        package let world: World
        package let network: any Network
        package let router: ChannelRouter
        package let module: (any WorldModule)?

        package func close() async {
            await module?.close()
            await talk.close()
            await addresses.close()
            await circle.close()
            await people.close()
            await engine.close()
            if let network = network as? IrohNetwork { await network.close() }
        }

        package func setOnline(_ online: Bool) async {
            await world.network.setOnline(online, peer)
            if online {
                await engine.catchUp()
                await talk.catchUp()
            }
        }

        package func invite(uses: Int? = nil) async throws -> InviteLink {
            let (ticket, _) = try await circle.makeInvite(uses: uses, validFor: .seconds(3600))
            return InviteLink(person: peer.person, ticket: ticket, device: peer.device, address: nil)
        }

        package func list() async throws -> SignedDeviceList {
            guard let list = try people.book.current(of: peer.person) else { throw WorldError.noList }
            return list
        }

        package func relation(of person: PersonID) async -> Relation? {
            await MainActor.run { directory.person(person)?.relation }
        }

        package func name(of person: PersonID) async -> String? {
            await MainActor.run { directory.person(person)?.profile.name }
        }
    }

    package func person(named name: String) async throws -> Node {
        let created = try LocalPerson.create(at: now)
        let node = try await node(created.person, list: created.list)
        try await node.people.setProfile(Profile(name: name))
        return node
    }

    package func device(of keeper: Node) async throws -> Node {
        let person = LocalPerson(person: keeper.peer.person, signer: .generate(), root: nil)
        try await keeper.people.add(person.listed)
        return try await node(person, list: try await keeper.list())
    }

    package func node(_ person: LocalPerson, list: SignedDeviceList?, wiring: Wiring? = nil) async throws -> Node {
        let peer = person.peer
        let secrets = wiring?.secrets ?? MemorySecrets()
        let store = try wiring?.store ?? Store.inMemory(schemas: schemas)
        if let list { try person.save(list, in: store, secrets: secrets) }
        let book = DeviceBook(store: store)
        let ends = EndBook(store: store)
        let opening = OpeningKeys(store: store, secrets: secrets)
        let now: @Sendable () -> UInt64 = { [self] in self.now }
        let membership = PeopleMembership(me: peer, book: book, ends: ends, opening: opening, records: RecordReader(), now: now)
        let hub = EventHub()
        let events = hub.subscribe()
        let history = await MainActor.run { HistoryStatus() }
        let devices = await MainActor.run { DeviceList() }
        let directory = await MainActor.run { FriendDirectory(me: peer.person) }
        let clock = HybridClock(device: peer.device, wall: now)
        let local = LocalDevice(peer: peer, signer: person.signer)
        let boards = wiring?.boards ?? self.boards
        let addresses = FriendAddresses(me: peer, boards: boards, lan: wiring == nil ? MemoryLan.Node(lan) : nil, headStart: .zero, now: now)
        let peopleDirectory = PeopleDirectory(book: book, me: peer.person)
        let base: any Network = try await wiring?.network(local, peopleDirectory, addresses) ?? network.node(for: peer)
        let router = ChannelRouter(base)
        let engine = SyncEngine(me: local, store: store, membership: membership, network: router.network(for: [SyncFrame.channel]), clock: clock, hub: hub, history: history)
        let people = People(person: person, secrets: secrets, book: book, ends: ends, opening: opening, engine: engine, membership: membership, hub: hub, devices: devices, now: now)
        membership.learner.attach { list in _ = try? await people.learn(list) }
        let circle = Circle(people: people, engine: engine, membership: membership, hub: hub, directory: directory, now: now)
        let talk = FriendTalk(circle: circle, people: people, network: router.network(for: [FriendFrame.channel]), addresses: addresses, retryPace: LinkKeeper.Pace(sweep: .milliseconds(200), longest: .seconds(1)))
        let parts = NodeParts(local: local, store: store, engine: engine, people: people, membership: membership, circle: circle, hub: hub, directory: directory, router: router, addresses: addresses, boards: boards, network: base, now: now)
        let module = try await module?(parts)
        router.start()
        await engine.start()
        try await people.start()
        try await circle.start()
        await talk.start()
        await addresses.attach(circle)
        peopleDirectory.attach(people)
        await addresses.publish(from: (base as? any AddressSource) ?? FixedAddress(address: DeviceAddress(endpoint: peer.device.bytes, relays: ["https://relay.example.org/"], direct: [])))
        try await module?.start()
        let area = FriendsArea(circle: circle, talk: talk, addresses: addresses)
        let node = Node(peer: peer, people: people, circle: circle, talk: talk, addresses: addresses, area: area, engine: engine, directory: directory, events: events, world: self, network: base, router: router, module: module)
        if wiring == nil {
            nodes.withLock { $0.append(node) }
            if meets { try await meet(nodes.withLock { $0 }) }
        }
        return node
    }

    package func meet(_ nodes: [Node]) async throws {
        for node in nodes {
            let credential = try Wire.encode(try await node.list())
            for other in nodes where other.peer != node.peer {
                _ = await other.people.admits(node.peer, signer: SigningKey.generate().verifyingKey, credential: credential)
            }
        }
    }

    package func befriend(_ one: Node, _ other: Node) async throws {
        try await one.talk.sendRequest(to: try await one.talk.lookUp(try await other.invite()))
        try await until { await other.relation(of: one.peer.person) == .requestReceived }
        try await other.area.accept(one.peer.person)
        try await until { await one.relation(of: other.peer.person) == .friend }
    }
}

package func eventually(_ timeout: Duration = .seconds(10), _ condition: @Sendable () async throws -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return try await condition()
}

package func until(_ timeout: Duration = .seconds(10), line: Int = #line, _ condition: @Sendable () async throws -> Bool) async throws {
    guard try await eventually(timeout, condition) else { throw WorldError.timedOut(line: line) }
}
