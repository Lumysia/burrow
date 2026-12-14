import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct LifecycleCaseTests {
    let world = World()

    func asked(_ ana: World.Node, by ben: World.Node) async throws {
        try await ben.talk.sendRequest(to: try await ben.talk.lookUp(try await ana.invite()))
        try #require(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
        try #require(try await eventually { await !ben.talk.needsTelling(ana.peer.person) })
    }

    @Test func twoDevicesAnsweringApartAgreeOnTheEndAndTellIt() async throws {
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let ben = try await world.person(named: "Ben")
        let asker = ben.peer.person
        try await asked(ana, by: ben)
        await ana.engine.catchUp()
        try #require(try await eventually { await tablet.relation(of: asker) == .requestReceived })
        await ben.setOnline(false)
        await tablet.setOnline(false)
        try await ana.area.decline(asker)
        world.advance(seconds: 20)
        try await tablet.area.accept(asker)
        await tablet.setOnline(true)
        await ana.engine.catchUp()
        try #require(try await eventually { tablet.circle.state.stage(of: asker) == .ended && ana.circle.state.stage(of: asker) == .ended })
        #expect(await ana.talk.needsTelling(asker))
        #expect(await tablet.talk.needsTelling(asker))
        await ben.setOnline(true)
        await ana.talk.catchUp()
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == nil })
    }

    @Test func aRenewedRequestIsAnsweredThroughItsNewReplySlot() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let introduction = try await ben.talk.lookUp(try await ana.invite())
        try await ben.talk.sendRequest(to: introduction)
        try #require(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
        try #require(try await eventually { await !ben.talk.needsTelling(ana.peer.person) })
        await ana.setOnline(false)
        try await ben.area.remove(ana.peer.person)
        try await ben.talk.sendRequest(to: introduction)
        try #require(await ben.talk.needsTelling(ana.peer.person))
        await ana.setOnline(true)
        await ben.talk.catchUp()
        try #require(try await eventually { await !ben.talk.needsTelling(ana.peer.person) })
        await ana.setOnline(false)
        world.advance(days: 2)
        await ben.addresses.publishAgain()
        try await ana.area.decline(ben.peer.person)
        #expect(await world.resolver(for: ana).address(of: ben.peer) != nil)
    }

    @Test func acceptingAFormerFriendStillFindsTheAsker() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ben, ana)
        try #require(try await eventually { await ana.circle.finding(of: ben.peer.person) != nil })
        let oldFinding = try #require(ben.circle.state.finding)
        try await ben.area.remove(ana.peer.person)
        try #require(try await eventually { ana.circle.state.stage(of: ben.peer.person) == .ended })
        try #require(try await eventually { await !ben.talk.needsTelling(ana.peer.person) })
        try #require(oldFinding != ben.circle.state.finding)
        world.advance(days: 2)
        try await asked(ana, by: ben)
        await ana.setOnline(false)
        await ben.addresses.publishAgain()
        try #require(await world.resolver(for: ana).address(of: ben.peer) != nil)
        try await ana.area.accept(ben.peer.person)
        #expect(await world.resolver(for: ana).address(of: ben.peer) != nil)
    }

    @Test func removingBeforeAnOfflineAcceptArrivesKeepsTheRoute() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await asked(ana, by: ben)
        await ana.setOnline(false)
        try await ana.area.accept(ben.peer.person)
        await ben.addresses.publishAgain()
        try #require(await world.resolver(for: ana).address(of: ben.peer) != nil)
        try await ana.area.remove(ben.peer.person)
        try #require(await ana.talk.needsTelling(ben.peer.person))
        #expect(await world.resolver(for: ana).address(of: ben.peer) != nil)
        await ana.setOnline(true)
        await ana.talk.catchUp()
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == nil })
    }

    @Test func cancellingARequestMadeByCodeFindsTheRecipient() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        await ana.addresses.publishAgain()
        let code = try #require(ana.circle.code())
        try await ben.area.sendRequest(to: try await ben.area.lookUp(code: code))
        try #require(try await eventually { await !ben.talk.needsTelling(ana.peer.person) })
        await ben.setOnline(false)
        try await ben.area.remove(ana.peer.person)
        try #require(await ben.talk.needsTelling(ana.peer.person))
        await ana.addresses.publishAgain()
        #expect(await world.resolver(for: ben).address(of: ana.peer) != nil)
    }

    @Test func aPendingRequestCrossesARootReplacement() async throws {
        let created = try LocalPerson.create(at: world.now)
        let secrets = MemorySecrets()
        let store = try Store.inMemory(schemas: world.schemas)
        let memory = Wiring(store: store, secrets: secrets, boards: world.boards) { [world] local, _, _ in world.network.node(for: local.peer) }
        let ana = try await world.node(created.person, list: created.list, wiring: memory)
        let ben = try await world.person(named: "Ben")
        try await world.meet([ana, ben])
        await ben.addresses.publishAgain()
        let code = try #require(ben.circle.code())
        try await ana.area.sendRequest(to: try await ana.area.lookUp(code: code))
        try #require(try await eventually { await ben.relation(of: ana.peer.person) == .requestReceived })
        await ben.setOnline(false)
        _ = try await ana.people.replaceRoot()
        await ana.close()
        let reopened = try #require(try LocalPerson.load(from: store, secrets: secrets))
        try #require(reopened.peer.person != ana.peer.person)
        let moved = try await world.node(reopened, list: nil, wiring: memory)
        #expect(await moved.relation(of: ben.peer.person) == .requestSent)
        #expect(await moved.name(of: ben.peer.person) == "Ben")
        #expect(await moved.talk.needsTelling(ben.peer.person))
        await ben.setOnline(true)
        try await world.meet([moved, ben])
        await moved.talk.catchUp()
        #expect(try await eventually { try ben.people.book.moved(ana.peer.person)?.new == moved.peer.person })
        #expect(await ben.relation(of: ana.peer.person) == .requestReceived)
        try await ben.people.confirm(ana.peer.person)
        #expect(try await eventually { await ben.relation(of: moved.peer.person) == .requestReceived })
    }

    @Test func aDeviceLinkedBeforeItsFirstSyncShowsTheRealCode() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let code = try await ana.area.friendCode()
        await ana.setOnline(false)
        let tablet = try await world.device(of: ana)
        let shown = Task { try await tablet.area.friendCode() }
        try await Task.sleep(for: .milliseconds(100))
        await ana.setOnline(true)
        await tablet.engine.catchUp()
        #expect(try await shown.value == code)
        await ana.addresses.publishAgain()
        #expect(try await ben.area.lookUp(code: code).person == ana.peer.person)
    }
}
