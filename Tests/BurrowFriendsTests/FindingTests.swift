import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct FindingTests {
    let world = FriendsWorld()

    @Test func friendsFindEachOthersDevicesOnTheBoardsAndStrangersDont() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.addresses.address(of: ana.peer)?.endpoint == ana.peer.device.bytes })
        #expect(await cleo.addresses.address(of: ana.peer) == nil)
    }

    @Test func removingAFriendMovesTheFindingSecretOutOfTheirReach() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let before = try #require(ana.circle.state.finding)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) == before })
        try await ana.area.remove(ben.peer.person)
        let after = try #require(ana.circle.state.finding)
        #expect(after != before)
        #expect(await ben.circle.finding(of: ana.peer.person) == nil)
        let pair = LogScope(.pair(ana.peer.person), me: ben.peer.person)
        #expect(try await ben.engine.records(of: FriendKinds.finding.name, rule: .latestPerKey, in: pair, of: ana.peer.person) != .latest([Data(): after]))
    }

    @Test func aLinkPassesOnAddressesWhenTheBoardsAreEmpty() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await !ana.addresses.pointers().isEmpty })
        world.boards.setReachable(false)
        await ana.setOnline(false)
        await ana.setOnline(true)
        #expect(try await eventually { await ben.addresses.address(of: ana.peer)?.endpoint == ana.peer.device.bytes })
    }

    @Test func aFriendCodeFindsThePersonUntilItIsReset() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let code = await ana.area.friendCode()
        #expect(try await eventually { (try? await ben.area.lookUp(code: code))?.profile.name == "Ana" })
        _ = try await ana.area.resetFriendCode()
        await #expect(throws: BurrowError.notFound) { try await ben.area.lookUp(code: code) }
        #expect(try await eventually { (try? await ben.area.lookUp(code: await ana.area.friendCode())) != nil })
    }

    @Test func anInviteWorksWhileTheDeviceThatMadeItIsOff() async throws {
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let ben = try await world.person(named: "Ben")
        let invite = try await ana.area.makeInvite(uses: nil, validFor: .seconds(3600))
        world.advance(seconds: 1)
        await ana.engine.catchUp()
        #expect(try await eventually { !(await tablet.area.invites()).isEmpty })
        await ana.setOnline(false)
        #expect(try await eventually { (try? await ben.area.lookUp(invite: invite.link))?.person == ana.peer.person })
        let introduction = try await ben.area.lookUp(invite: invite.link)
        try await ben.area.sendRequest(to: introduction)
        #expect(try await eventually { await tablet.relation(of: ben.peer.person) == .requestReceived })
    }
}
