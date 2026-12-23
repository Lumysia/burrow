@testable import BurrowCarriers
@testable import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import GRDB
import Testing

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
        #expect(try await eventually { cai.kept(for: ben) == 0 })
    }

    @Test func aKeeperHandsAParcelOnlyToTheDeviceThatCanOpenIt() async throws {
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0) }
        let (ana, ben, cai) = try await circleOfThree(world)
        let mal = try await world.person(named: "Mal")
        try await mal.engine.register([note])
        try await world.befriend(mal, ben)
        try await world.befriend(mal, cai)
        #expect(try await eventually { await mal.carriers.membership.sealingKey(of: ben.peer) != nil })
        let bens = try #require(await mal.carriers.membership.sealingKey(of: ben.peer))
        await ben.setOnline(false)
        let before = await ben.heard(from: ana)
        try await ana.say("while you were away", to: ben)
        #expect(try await eventually { cai.kept(for: ben) == 1 })

        var talk = FrameTalk(try await mal.router.network(for: []).link(to: cai.peer).open(KeepFrame.channel), within: .seconds(5))
        await talk.send(.ask([bens]))
        guard case .prove(let challenges) = await talk.next(), let challenge = challenges.first else { Issue.record("no challenge"); return }
        let relayed = try KeyProof.answer(challenge, with: #require(ben.carriers.keys.held().first), from: mal.peer, to: ben.peer)
        #expect(relayed.isEmpty)
        await talk.send(.proof([relayed]))
        #expect(await talk.next() == .end)
        await talk.send(.took(Array(0...10)))
        #expect(await talk.next() == .end)
        talk.end()
        #expect(cai.kept(for: ben) == 1)

        await ana.setOnline(false)
        await ben.setOnline(true)
        #expect(try await eventually { await ben.heard(from: ana) > before })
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
