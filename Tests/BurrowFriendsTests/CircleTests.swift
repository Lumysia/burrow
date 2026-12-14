import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct CircleTests {
    let world = World()

    @Test func friendsShareAPairScopeAndSeeEachOthersProfile() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        await ana.engine.catchUp()
        #expect(try await eventually { await ben.name(of: ana.peer.person) == "Ana" })
        #expect(try await eventually { await ana.name(of: ben.peer.person) == "Ben" })
        #expect(await ben.relation(of: ana.peer.person) == .friend)
        #expect(await ana.people.membership.scopes(sharedWith: ben.peer.person) == [LogScope(.pair(ben.peer.person), me: ana.peer.person)])
        #expect(try await eventually { await ana.people.membership.sealingKey(of: ben.peer) != nil })
    }

    @Test func anEndBeatsAConcurrentAcceptAndANewStartBeatsTheEnd() async throws {
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let ben = PersonID.random()
        try await ana.circle.move(ben, to: .received, note: nil)
        await ana.engine.catchUp()
        #expect(try await eventually { await tablet.circle.state.stage(of: ben) == .received })

        await tablet.setOnline(false)
        try await ana.circle.move(ben, to: .friend, note: nil)
        try await tablet.circle.move(ben, to: .ended, note: nil)
        await tablet.setOnline(true)
        #expect(try await eventually { await ana.circle.state.stage(of: ben) == .ended && tablet.circle.state.stage(of: ben) == .ended })

        try await tablet.circle.move(ben, to: .sent, note: nil)
        #expect(try await eventually { await ana.circle.state.friendships[ben] == Friendship(epoch: 2, stage: .sent) })
    }

    @Test func blockingEndsTheFriendshipDropsThePairAndRefusesTheirDevices() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        var events = ana.events.makeAsyncIterator()

        try await ana.circle.setBlocked(true, ben.peer.person)
        #expect(await ana.relation(of: ben.peer.person) == .blocked)
        #expect(await ana.people.membership.scopes(sharedWith: ben.peer.person).isEmpty)
        let credential = try Wire.encode(try await ben.list())
        #expect(await !ana.people.admits(ben.peer, signer: ben.people.signer.verifyingKey, credential: credential))
        while let event = await events.next() {
            if case .friendRemoved(let person) = event { #expect(person == ben.peer.person); break }
        }

        try await ana.circle.setBlocked(false, ben.peer.person)
        #expect(await ana.relation(of: ben.peer.person) == nil)
        #expect(await ana.people.admits(ben.peer, signer: ben.people.signer.verifyingKey, credential: credential))
    }

    @Test func nicknamesAndMutesFollowThePersonToEveryDevice() async throws {
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        try await ana.circle.setNickname("Benny", for: ben.peer.person)
        try await ana.circle.setMuted(true, ben.peer.person)
        await ana.engine.catchUp()
        #expect(try await eventually {
            await MainActor.run { tablet.directory.person(ben.peer.person).map { $0.displayName == "Benny" && $0.isMuted } ?? false }
        })
    }
}
