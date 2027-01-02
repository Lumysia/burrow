import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct RequestTests {
    let world = World()

    @Test func anInviteLeadsToARequestThatAnotherDeviceAccepts() async throws {
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let ben = try await world.person(named: "Ben")
        let link = try #require(InviteLink(try await ana.invite(uses: 1).url))

        let introduction = try await ben.talk.lookUp(link)
        #expect(introduction.profile.name == "Ana")
        try await ben.talk.sendRequest(to: introduction)
        #expect(await ben.relation(of: ana.peer.person) == .requestSent)
        #expect(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
        #expect(await ana.name(of: ben.peer.person) == "Ben")
        #expect(ana.circle.openInvites().isEmpty)

        await ana.engine.catchUp()
        #expect(try await eventually { await tablet.relation(of: ben.peer.person) == .requestReceived })
        try await tablet.area.accept(ben.peer.person)
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == .friend })
        #expect(try await eventually { await ana.relation(of: ben.peer.person) == .friend })
        #expect(try await eventually { await ben.name(of: ana.peer.person) == "Ana" })
    }

    @Test func aUsedUpRevokedOrForeignTicketGetsNoIntroduction() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        let once = try await ana.invite(uses: 1)
        try await ben.talk.sendRequest(to: try await ben.talk.lookUp(once))
        #expect(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
        await #expect(throws: BurrowError.notFound) { try await cleo.talk.lookUp(once) }

        let revoked = try await ana.invite()
        try await ana.circle.revokeInvite(revoked.ticket.id)
        await #expect(throws: BurrowError.notFound) { try await cleo.talk.lookUp(revoked) }

        let forged = InviteLink(person: ana.peer.person, ticket: Ticket(id: once.ticket.id, secret: Data(repeating: 0, count: 16)), device: ana.peer.device, address: nil)
        await #expect(throws: BurrowError.notFound) { try await cleo.talk.lookUp(forged) }
    }

    @Test func aResetOrSwitchedOffCodeStopsNewRequestsOnly() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        let salt = try #require(ana.circle.state.codeSalt)
        try await ben.talk.sendRequest(to: try await ben.talk.lookUp(ana.peer, way: .code(salt: salt)))
        #expect(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
        try await ana.area.accept(ben.peer.person)
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == .friend })

        let code = try await ana.circle.resetCode()
        #expect(code != FriendCode(person: ana.peer.person, salt: salt))
        await #expect(throws: BurrowError.notFound) { try await cleo.talk.lookUp(ana.peer, way: .code(salt: salt)) }
        try await ana.circle.setFindableByCode(false)
        await #expect(throws: BurrowError.notFound) { try await cleo.talk.lookUp(ana.peer, way: .code(salt: try #require(ana.circle.state.codeSalt))) }
        #expect(await ana.relation(of: ben.peer.person) == .friend)
    }

    @Test func handingOverLeavesARequestThatWaitedAtTheStart() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let introduction = try await ben.talk.lookUp(try await ana.invite())
        await world.network.setOnline(false, ana.peer)
        try await ben.talk.sendRequest(to: introduction)
        await ben.talk.close()
        let directory = await ben.circle.directory
        let tried = try #require(await MainActor.run { directory.lastTried[ana.peer.person] })
        let later = FriendTalk(circle: ben.circle, people: ben.people, network: ben.network, addresses: nil)
        await later.start()
        await later.handOver()
        #expect(await MainActor.run { directory.lastTried[ana.peer.person] } == tried)
        await later.close()
    }

    @Test func aRequestToADeviceThatWentAwayArrivesWhenItIsBack() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let introduction = try await ben.talk.lookUp(try await ana.invite())
        await world.network.setOnline(false, ana.peer)
        try await ben.talk.sendRequest(to: introduction)
        let directory = await ben.circle.directory
        #expect(await MainActor.run { directory.lastTried[ana.peer.person] } != nil)
        #expect(await MainActor.run { directory.undelivered } == [ana.peer.person])
        #expect(await ana.relation(of: ben.peer.person) == nil)

        await world.network.setOnline(true, ana.peer)
        #expect(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
        #expect(try await eventually { await MainActor.run { directory.lastTried[ana.peer.person] } == nil })
        #expect(try await eventually { await MainActor.run { directory.undelivered }.isEmpty })
        try await ana.area.accept(ben.peer.person)
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == .friend })
    }

    @Test func aRemovalReachesAFriendWhoWasOffline() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await ben.talk.sendRequest(to: try await ben.talk.lookUp(try await ana.invite()))
        #expect(try await eventually { await ana.relation(of: ben.peer.person) == .requestReceived })
        try await ana.area.accept(ben.peer.person)
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == .friend })

        await ben.setOnline(false)
        try await ana.area.remove(ben.peer.person)
        #expect(await ben.relation(of: ana.peer.person) == .friend)
        await ben.setOnline(true)
        await ana.talk.catchUp()
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == nil })
        #expect(await ben.people.membership.scopes(sharedWith: ana.peer.person).isEmpty)
    }
}
