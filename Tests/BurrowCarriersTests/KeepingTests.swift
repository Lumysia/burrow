@testable import BurrowCarriers
@testable import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import GRDB
import Testing

struct Carriers: WorldModule {
    let keeping: Keeping
    let courier: Courier
    let kept: KeptParcels
    let keys: OpeningKeys

    init(_ parts: NodeParts, policy: KeepingPolicy = KeepingPolicy(), delay: Duration = .milliseconds(200)) {
        kept = KeptParcels(store: parts.store, policy: policy, now: parts.now)
        keys = parts.membership.opening
        keeping = Keeping(me: parts.local.peer, network: parts.router.network(for: [KeepFrame.channel]), circle: parts.membership.circle, keys: parts.membership.opening, kept: kept, delay: delay)
        courier = Courier(me: parts.local.peer, engine: parts.engine, membership: parts.membership, carriers: [keeping])
    }

    func start() async throws {
        try await courier.start()
    }

    func close() async {
        await courier.close()
        keeping.close()
    }
}

extension KeptParcels {
    func count(from sender: PersonID? = nil) throws -> Int {
        try store.database.read { db in
            if let sender { return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM carriers_kept WHERE sender = ?", arguments: [sender.bytes]) ?? 0 }
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM carriers_kept") ?? 0
        }
    }

    func everything() throws -> Data {
        try store.database.read { db in try Data.fetchAll(db, sql: "SELECT recipient_key || parcel FROM carriers_kept").reduce(Data(), +) }
    }
}

let note = KindDescriptor(name: "test.note", category: .message(version: 1), maximumBytes: 64 * 1024, retention: .forever)

extension World.Node {
    var carriers: Carriers { module as! Carriers }

    func say(_ text: String, to other: World.Node) async throws {
        _ = try await engine.append(AppPayload(kind: note.name, version: 1, bytes: Data(text.utf8)), to: LogScope(.pair(other.peer.person), me: peer.person))
    }

    func heard(from other: World.Node) async -> UInt64 {
        let pair = LogScope(.pair(other.peer.person), me: peer.person)
        return (try? await engine.database { db in try db.log(pair, other.peer.device).contiguous }) ?? 0
    }

    func kept(for other: World.Node) -> Int {
        carriers.kept.waiting(for: (try? other.carriers.keys.ids()) ?? []).count
    }

    func keptCount() -> Int {
        (try? carriers.kept.count()) ?? 0
    }

    func heldMarks() async -> [HeldMark: UInt64] {
        guard case .maximum(let values) = try? await engine.state(of: CarrierKinds.held.name) else { return [:] }
        return Dictionary(uniqueKeysWithValues: values.compactMap { key, value in (try? Wire.decode(HeldMark.self, from: key, limit: 1024)).map { ($0, value) } })
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct KeepingTests {
    func circleOfThree(_ world: World) async throws -> (World.Node, World.Node, World.Node) {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cai = try await world.person(named: "Cai")
        for node in [ana, ben, cai] { try await node.engine.register([note]) }
        try await world.befriend(ana, ben)
        try await world.befriend(ana, cai)
        try await world.befriend(ben, cai)
        return (ana, ben, cai)
    }

    @Test func aMutualFriendKeepsWhatAnOfflineFriendMissedAndHandsItOverWhenTheyReturn() async throws {
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0) }
        let (ana, ben, cai) = try await circleOfThree(world)
        await ben.setOnline(false)
        let before = await ben.heard(from: ana)
        try await ana.say("while you were away", to: ben)
        #expect(try await eventually { cai.keptCount() == 1 })
        let pair = LogScope(.pair(ben.peer.person), me: ana.peer.person)
        #expect(try await eventually { await ana.heldMarks()[HeldMark(scope: pair, author: ana.peer.device, heldBy: .mutualFriend)] != nil })

        await ana.setOnline(false)
        await ben.setOnline(true)
        #expect(try await eventually { await ben.heard(from: ana) > before })
        #expect(try await eventually { cai.keptCount() == 0 })
    }

    @Test func nothingIsKeptWhenTheFriendIsOnline() async throws {
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0) }
        let (ana, ben, cai) = try await circleOfThree(world)
        await ana.engine.catchUp()
        try await Task.sleep(for: .milliseconds(600))
        let kept = cai.keptCount()
        let before = await ben.heard(from: ana)
        try await ana.say("hello", to: ben)
        #expect(try await eventually { await ben.heard(from: ana) > before })
        try await Task.sleep(for: .milliseconds(600))
        #expect(cai.keptCount() == kept)
    }

    @Test func aKeeperTakesOnlyFromFriendsAndOnlyItsShareOfEach() async throws {
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, policy: KeepingPolicy(perFriend: 6000, life: .seconds(60))) }
        let (ana, ben, cai) = try await circleOfThree(world)
        let stranger = try await world.person(named: "Dee")
        try await stranger.engine.register([note])
        let kept = cai.carriers.kept
        let parcel = SealedParcel(recipientKey: Digest(suite: .one, bytes: Data(repeating: 1, count: 32)), sealed: Sealed(suite: .one, encapsulated: Data(count: 1120), ciphertext: Data(count: 1500)))
        #expect(kept.keep(parcel, from: ana.peer.person) != nil)
        #expect(kept.keep(parcel, from: ana.peer.person) != nil)
        #expect(kept.keep(parcel, from: ben.peer.person) != nil)
        #expect(kept.keep(parcel, from: ana.peer.person) != nil)
        #expect(try kept.count(from: ana.peer.person) == 2)
        #expect(try kept.count(from: ben.peer.person) == 1)
        world.advance(seconds: 61)
        #expect(kept.waiting(for: [parcel.recipientKey]).isEmpty)

        let link = try await stranger.router.network(for: []).link(to: cai.peer)
        let channel = try await link.open(KeepFrame.channel)
        var talk = FrameTalk(channel, within: .seconds(5))
        await talk.send(.hold(parcel))
        #expect(await talk.next() == nil)
        talk.end()
        #expect(cai.keptCount() == 0)
    }

    @Test func whatAKeeperStoresNamesNobody() async throws {
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0) }
        let (ana, ben, cai) = try await circleOfThree(world)
        await ben.setOnline(false)
        try await ana.say("secret plans", to: ben)
        #expect(try await eventually { cai.keptCount() == 1 })
        let stored = try cai.carriers.kept.everything()
        for id in [ana.peer.person.bytes, ben.peer.person.bytes, ana.peer.device.bytes, ben.peer.device.bytes, Data("secret plans".utf8)] {
            #expect(stored.range(of: id) == nil)
        }
    }
}
