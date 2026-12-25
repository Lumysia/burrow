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

    @Test func aSlowerLookAtManyPeopleNeverPutsBackAnOlderName() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let others = (0..<100).map { _ in PersonID.random() }
        for other in others { try await ana.engine.apply(.insert(other.bytes), to: FriendKinds.blocked.name) }
        try await until { await ana.relation(of: others[99]) == .blocked }
        for name in (0..<10).map({ "Ben \($0)" }) {
            let slower = Task { await ana.circle.show(Set(others + [ben.peer.person])) }
            try await ben.people.setProfile(Profile(name: name))
            try await until { await ana.name(of: ben.peer.person) == name }
            await slower.value
            #expect(await ana.name(of: ben.peer.person) == name)
        }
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

    @Test func whoeverIsFriendedAgainGetsWhatChangedInBetween() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        try await until { await ben.circle.finding(of: ana.peer.person) == ana.circle.finding(of: ana.peer.person) }
        try await ana.area.remove(ben.peer.person)
        try await until { await ben.relation(of: ana.peer.person) != .friend }
        try await ana.people.setProfile(Profile(name: "Ana Two"))
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.name(of: ana.peer.person) == "Ana Two" })
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) == ana.circle.finding(of: ana.peer.person) })
    }

    @Test func aNewFriendGetsWhatADeviceRemovedSinceHadSet() async throws {
        let world = World(meets: false)
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        await tablet.engine.catchUp()
        world.advance(seconds: 1)
        try await tablet.people.setProfile(Profile(name: "Ana from the tablet"))
        try await until { PeopleKinds.ownProfile(in: try? await ana.engine.state(of: PeopleKinds.profile.name)).name == "Ana from the tablet" }
        try await ana.people.remove(tablet.peer.device)
        let ben = try await world.person(named: "Ben")
        try await world.meet([ana, ben])
        try await world.befriend(ana, ben)
        await ana.engine.catchUp()
        #expect(try await eventually {
            let shared = try await ben.engine.records(of: PeopleKinds.profile.name, rule: .latestPerKey, in: LogScope(.pair(ana.peer.person), me: ben.peer.person), of: ana.peer.person)
            return PeopleKinds.ownProfile(in: shared).name == "Ana from the tablet"
        })
    }
}
