@testable import BurrowCarriers
import BurrowCore
@testable import BurrowFriends
import BurrowNetwork
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestNetwork
import BurrowTestWorld
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(4)))
struct NetworkCarriersTests {
    struct Person {
        let created: LocalPerson
        let list: SignedDeviceList?
        let wiring: Wiring
    }

    let world = World(live: true, schemas: [KeptParcels.schema]) { Carriers($0, delay: .seconds(1)) }

    func person(_ net: TestNetwork, _ boards: TestBoards) async throws -> Person {
        let created = try LocalPerson.create(at: world.now)
        let wiring = Wiring(store: try Store.inMemory(schemas: world.schemas), secrets: MemorySecrets(), boards: try await Boards.start(boards.settings())) { local, directory, addresses in
            try await net.device(local, directory: directory, addresses: addresses).network
        }
        return Person(created: created.person, list: created.list, wiring: wiring)
    }

    func start(_ person: Person, named name: String? = nil) async throws -> World.Node {
        let node = try await world.node(person.created, list: person.list, wiring: person.wiring)
        try await node.engine.register([note])
        if let name { try await node.people.setProfile(Profile(name: name)) }
        return node
    }

    func befriend(_ one: World.Node, _ other: World.Node) async throws {
        let invite = try await other.area.makeInvite(uses: 1, validFor: .seconds(3600))
        try await one.area.sendRequest(to: try await one.area.lookUp(invite: invite.link))
        try #require(try await eventually(.seconds(30)) { await other.relation(of: one.peer.person) == .requestReceived }, "request")
        try await other.area.accept(one.peer.person)
        try #require(try await eventually(.seconds(30)) { await one.relation(of: other.peer.person) == .friend }, "accept")
    }

    @Test func aMessageWaitsWithAKeeperThroughEveryoneGoingOfflineAndReachesTheFriendWhenTheyMeet() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let (anaPerson, benPerson, caiPerson) = (try await person(net, boards), try await person(net, boards), try await person(net, boards))
        let ana = try await start(anaPerson, named: "Ana")
        let ben = try await start(benPerson, named: "Ben")
        let cai = try await start(caiPerson, named: "Cai")
        try await befriend(ana, ben)
        try await befriend(ana, cai)
        try await befriend(ben, cai)
        let pair = LogScope(.pair(ben.peer.person), me: ana.peer.person)
        try #require(try await eventually(.seconds(30)) { await cai.engine.sharedScopes(with: ana.peer).count == 1 }, "scopes")

        let before = await ben.heard(from: ana)
        await ben.close()
        try await ana.say("are you there?", to: ben)
        let sent = try await ana.engine.database { db in try db.log(pair, ana.peer.device).contiguous }
        try #require(try await eventually(.seconds(30)) { cai.keptCount() > 0 }, "kept")
        #expect(try await eventually(.seconds(10)) { await ana.heldMarks()[HeldMark(scope: pair, author: ana.peer.device, heldBy: .mutualFriend)] ?? 0 >= sent })
        await ana.close()
        await cai.close()

        let benAgain = try await start(Person(created: benPerson.created, list: nil, wiring: benPerson.wiring))
        await benAgain.engine.catchUp()
        try await Task.sleep(for: .seconds(2))
        #expect(await benAgain.heard(from: ana) <= before)

        let caiAgain = try await start(Person(created: caiPerson.created, list: nil, wiring: caiPerson.wiring))
        await caiAgain.engine.catchUp()
        await benAgain.engine.catchUp()
        #expect(try await eventually(.seconds(60)) { await benAgain.heard(from: ana) > before })
        #expect(try await eventually(.seconds(30)) { caiAgain.kept(for: benAgain) == 0 })

        await benAgain.close()
        await caiAgain.close()
        await boards.stop()
        await net.stop()
    }
}
