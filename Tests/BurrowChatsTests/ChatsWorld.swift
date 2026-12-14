import BurrowCore
import BurrowNetwork
@testable import BurrowChats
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

    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError) {
        records.withLock { records in
            if (records[slot.secret]?.sequence ?? .min) < sequence { records[slot.secret] = BoardRecord(sequence: sequence, value: value) }
        }
    }

    func get(_ slot: BoardSlot) async -> [BoardRecord] {
        records.withLock { $0[slot.secret] }.map { [$0] } ?? []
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
    let boards: any FindingBoards
    let wiring: @Sendable (LocalDevice, PeopleDirectory, FriendAddresses) async throws -> any Network
}

final class ChatsWorld: Sendable {
    let network = MemoryNetwork()
    let boards = MemoryBoards()
    private let clock = Mutex<UInt64>(1_800_000_000_000)
    private let nodes = Mutex<[Node]>([])
    private let live: Bool

    init(live: Bool = false) {
        self.live = live
    }

    var now: UInt64 { live ? UInt64(Date().timeIntervalSince1970 * 1000) : clock.withLock { $0 } }

    func advance(seconds: UInt64) {
        clock.withLock { $0 += seconds * 1000 }
    }

    struct Node: Sendable {
        let peer: PeerDevice
        let people: People
        let circle: Circle
        let talk: FriendTalk
        let addresses: FriendAddresses
        let engine: SyncEngine
        let chats: Chats
        let area: ConversationsArea
        let events: AsyncStream<BurrowEvent>
        let world: ChatsWorld

        var list: ChatList { area.list }

        func close() async {
            await chats.close()
            await talk.close()
            await addresses.close()
            await circle.close()
            await people.close()
            await engine.close()
            if let network = (await engine.network) as? IrohNetwork { await network.close() }
        }

        func setOnline(_ online: Bool) async {
            await world.network.setOnline(online, peer)
            if online {
                await engine.catchUp()
                await talk.catchUp()
            }
        }

        func list() async throws -> SignedDeviceList {
            try #require(try people.book.current(of: peer.person))
        }

        func items() async -> [ChatListItem] {
            await MainActor.run { area.list.items }
        }

        func item(_ scope: Scope) async -> ChatListItem? {
            await items().first { $0.id == scope }
        }

        func messages(_ scope: Scope) async throws -> [Message] {
            let view = await area.open(scope)
            try await view.loadOlder()
            return await MainActor.run { view.messages }
        }

        func message(_ id: MessageID) async throws -> Message? {
            try await messages(id.scope).first { $0.id == id }
        }
    }

    static let schemas = [SyncTables.schema, DeviceBook.schema, EndBook.schema, OpeningKeys.schema, LocalPerson.schema, People.requestSchema, ToldBook.schema, ChatProjection.schema]

    func person(named name: String, live: Live? = nil) async throws -> Node {
        let created = try LocalPerson.create(at: now)
        let node = try await node(created.person, list: created.list, live: live)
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
        let secrets = MemorySecrets()
        let store = try Store.inMemory(schemas: Self.schemas)
        if let list { try person.save(list, in: store, secrets: secrets) }
        let book = DeviceBook(store: store)
        let ends = EndBook(store: store)
        let opening = OpeningKeys(store: store, secrets: secrets)
        let membership = PeopleMembership(me: peer, book: book, ends: ends, opening: opening, records: RecordReader()) { [self] in now }
        let hub = EventHub()
        let events = hub.subscribe()
        let (history, devices, directory) = await MainActor.run { (HistoryStatus(), DeviceList(), FriendDirectory(me: peer.person)) }
        let chatList = await MainActor.run { ChatList(directory: directory) }
        let clock = HybridClock(device: peer.device) { [self] in now }
        let local = LocalDevice(peer: peer, signer: person.signer)
        let addresses = FriendAddresses(me: peer, boards: live?.boards ?? boards, lan: nil) { [self] in now }
        let peopleDirectory = PeopleDirectory(book: book, me: peer.person)
        let base: any Network = try await live?.wiring(local, peopleDirectory, addresses) ?? network.node(for: peer)
        let router = ChannelRouter(base)
        let engine = SyncEngine(me: local, store: store, membership: membership, network: router.network(for: [SyncFrame.channel]), clock: clock, hub: hub, history: history)
        let people = People(person: person, secrets: secrets, book: book, ends: ends, opening: opening, engine: engine, membership: membership, hub: hub, devices: devices) { [self] in now }
        let circle = Circle(people: people, engine: engine, membership: membership, hub: hub, directory: directory) { [self] in now }
        let talk = FriendTalk(circle: circle, people: people, network: router.network(for: [FriendFrame.channel]), told: ToldBook(store: store), addresses: addresses)
        let chats = Chats(me: peer, engine: engine, store: store, membership: membership, hub: hub, list: chatList, history: history) { [self] in now }
        await engine.project(into: chats.projection)
        router.start()
        await engine.start()
        try await people.start()
        try await circle.start()
        try await chats.start()
        await talk.start()
        await addresses.attach(circle)
        peopleDirectory.attach(people)
        await addresses.publish(from: (base as? any AddressSource) ?? FixedAddress(address: DeviceAddress(endpoint: peer.device.bytes, relays: ["https://relay.example.org/"], direct: [])))
        let node = Node(peer: peer, people: people, circle: circle, talk: talk, addresses: addresses, engine: engine, chats: chats, area: ConversationsArea(chats: chats), events: events, world: self)
        if live == nil {
            nodes.withLock { $0.append(node) }
            try await meet(nodes.withLock { $0 })
        }
        await engine.catchUp()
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
        let (ticket, _) = try await other.circle.makeInvite(uses: nil, validFor: .seconds(3600))
        try await one.talk.sendRequest(to: try await one.talk.lookUp(InviteLink(person: other.peer.person, ticket: ticket, device: other.peer.device, address: nil)))
        #expect(try await eventually { other.circle.state.stage(of: one.peer.person) == .received })
        try await other.circle.move(one.peer.person, to: .friend)
        #expect(try await eventually { await one.chats.canWrite(LogScope(.pair(other.peer.person), me: one.peer.person)) })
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
