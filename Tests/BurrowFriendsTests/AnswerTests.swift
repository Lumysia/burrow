import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct AnswerTests {
    let world = World()

    func asked(_ ana: World.Node, by ben: World.Node) async throws {
        try await ben.talk.sendRequest(to: try await ben.talk.lookUp(try await ana.invite()))
        #expect(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
    }

    @Test(arguments: [true, false])
    func anAnswerGivenOfflineKeepsARouteToTheAsker(_ accepting: Bool) async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await asked(ana, by: ben)
        await ana.setOnline(false)
        if accepting { try await ana.area.accept(ben.peer.person) } else { try await ana.area.decline(ben.peer.person) }
        world.boards.setReachable(true)
        let fresh = await world.resolver(for: ana)
        #expect(await fresh.address(of: ben.peer) != nil)
        #expect(await ana.talk.needsTelling(ben.peer.person))
        if accepting { #expect(await ana.name(of: ben.peer.person) == "Ben") }
        await ana.setOnline(true)
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == (accepting ? .friend : nil) })
        #expect(try await eventually { await !ana.talk.needsTelling(ben.peer.person) })
    }

    @Test func anotherDeviceThatNeverMetTheAskerDeliversTheAnswer() async throws {
        let world = World(meets: false)
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let ben = try await world.person(named: "Ben")
        try await world.meet([ana, tablet])
        try await ben.talk.sendRequest(to: try await ben.talk.lookUp(try await ana.invite()))
        await ana.engine.catchUp()
        #expect(try await eventually { await tablet.relation(of: ben.peer.person) == .requestReceived })
        await ana.setOnline(false)
        try await tablet.area.decline(ben.peer.person)
        await tablet.talk.catchUp()
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == nil })
    }

    @Test func aRequestSentAgainBeforeTheRemovalArrivedAsksForANewYes() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let invite = try await ana.invite()
        try await ben.talk.sendRequest(to: try await ben.talk.lookUp(invite))
        #expect(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
        try await ana.area.accept(ben.peer.person)
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == .friend })
        await ana.setOnline(false)
        try await ben.area.remove(ana.peer.person)
        try await ben.talk.sendRequest(to: Introduction(person: ana.peer.person, profile: Profile(name: "Ana")))
        #expect(await ben.talk.needsTelling(ana.peer.person))
        await ana.setOnline(true)
        await ben.talk.catchUp()
        #expect(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
        #expect(await ben.relation(of: ana.peer.person) == .requestSent)
        try await ana.area.accept(ben.peer.person)
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == .friend })
    }

    @Test func anOfflineRemovalStillFindsTheRemovedFriendDaysLater() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ana.circle.finding(of: ben.peer.person) != nil })
        await ana.setOnline(false)
        try await ana.area.remove(ben.peer.person)
        world.advance(days: 2)
        await ben.addresses.publishAgain()
        #expect(await world.resolver(for: ana).address(of: ben.peer) != nil)
        await ana.setOnline(true)
        await ana.talk.catchUp()
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == nil })
    }

    @Test func aLinkedDeviceKeepsTheFriendCodeAndFindingSecret() async throws {
        let ana = try await world.person(named: "Ana")
        let code = try await ana.area.friendCode()
        let finding = try #require(ana.circle.state.finding)
        world.advance(seconds: 120)
        let tablet = try await world.device(of: ana)
        await ana.engine.catchUp()
        await tablet.engine.catchUp()
        #expect(try await eventually { ana.circle.state.codeSalt == tablet.circle.state.codeSalt && ana.circle.state.finding == tablet.circle.state.finding })
        #expect(try await ana.area.friendCode() == code)
        #expect(ana.circle.state.finding == finding)
    }
}
