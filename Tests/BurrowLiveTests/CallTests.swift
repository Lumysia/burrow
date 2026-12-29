import BurrowCore
@testable import BurrowLive
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

final class Watched<Value: Sendable>: Sendable {
    private let newest: Mutex<Value>

    init(_ start: Value, _ stream: AsyncStream<Value>) {
        newest = Mutex(start)
        Task { for await value in stream { newest.withLock { $0 = value } } }
    }

    var value: Value { newest.withLock { $0 } }
}

extension World.Node {
    var rings: Watched<[RingingCall]> { Watched([], live.calls.ringing) }

    func inCall(_ scope: Scope) -> Watched<[VoicePerson]> { Watched([], live.calls.people(in: scope)) }
}

@Suite(.timeLimit(.minutes(1)))
struct CallTests {
    @Test func aFriendIsRungJoinsAndBothHearEachOther() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let (toBen, toAna) = (Scope.pair(ben.peer.person), Scope.pair(ana.peer.person))
        let rings = ben.rings
        let seen = ben.inCall(toAna)
        let atAna = VoiceView(try await ana.live.calls.join(toBen))
        #expect(try await eventually { rings.value.map(\.scope) == [toAna] && rings.value.first?.from == ana.peer.person })
        #expect(try await eventually { seen.value.map(\.peer) == [ana.peer] })
        atAna.say(1)

        let atBen = VoiceView(try await ben.live.calls.join(toAna))
        let both = [ana.peer, ben.peer]
        #expect(try await eventually { rings.value.isEmpty && atAna.present.sorted { $0.device < $1.device } == both.sorted { $0.device < $1.device } && atBen.present.count == 2 })
        atAna.say(2)
        atBen.say(5)
        #expect(try await eventually { atBen.numbers(from: ana.peer) == [2] && atAna.numbers(from: ben.peer) == [5] })
        atBen.line.setMuted(true)
        atBen.say(6)
        #expect(try await eventually { atAna.person(ben.peer)?.isMuted == true })

        await ben.setOnline(false)
        #expect(try await eventually { atAna.present == [ana.peer] })
        await ben.setOnline(true)
        #expect(try await eventually { atAna.person(ben.peer)?.isMuted == true })

        await atBen.line.leave()
        #expect(try await eventually { atBen.isOver && atAna.present == [ana.peer] })
        #expect(rings.value.isEmpty && atAna.numbers(from: ben.peer) == [5])
        let calls = try await ben.chat.conversations.messages(of: [CallStart.kind], in: toAna)
        #expect(calls.map(\.sender) == [ana.peer.person])
    }

    @Test func decliningQuietensEveryOwnDeviceAndHangingUpEndsTheRing() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let tablet = try await world.device(of: ben)
        let toAna = Scope.pair(ana.peer.person)
        try await until { await tablet.relation(of: ana.peer.person) == .friend }
        let (rings, tabletRings) = (ben.rings, tablet.rings)
        let first = try await ana.live.calls.join(.pair(ben.peer.person))
        #expect(try await eventually { rings.value.count == 1 && tabletRings.value.count == 1 })
        try await ben.live.calls.decline(toAna)
        #expect(try await eventually { rings.value.isEmpty && tabletRings.value.isEmpty })
        await first.leave()

        world.advance(seconds: 90)
        let second = try await ana.live.calls.join(.pair(ben.peer.person))
        #expect(try await eventually { rings.value.count == 1 && tabletRings.value.count == 1 })
        await second.leave()
        #expect(try await eventually { rings.value.isEmpty && tabletRings.value.isEmpty })
    }

    @Test func onlyAFriendsDeviceThatDoesntAnswerIsRungThroughTheDoorbell() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let tablet = try await world.device(of: ben)
        try await until { await tablet.relation(of: ana.peer.person) == .friend }
        await tablet.setOnline(false)
        let line = try await ana.live.calls.join(.pair(ben.peer.person))
        #expect(try await eventually { ana.rung == [tablet.peer] })
        await line.leave()
    }

    @Test func joiningOnAnotherDeviceMovesTheCall() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let tablet = try await world.device(of: ben)
        try await until { await tablet.relation(of: ana.peer.person) == .friend }
        let toAna = Scope.pair(ana.peer.person)
        let atAna = VoiceView(try await ana.live.calls.join(.pair(ben.peer.person)))
        let atBen = VoiceView(try await ben.live.calls.join(toAna))
        #expect(try await eventually { atAna.present.count == 2 })
        let onTablet = VoiceView(try await tablet.live.calls.join(toAna))
        #expect(try await eventually { atBen.isOver && atAna.present == [ana.peer, tablet.peer] && onTablet.present == [ana.peer, tablet.peer] })
    }

    @Test func onlyPeopleOfTheConversationGetIn() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        try await world.befriend(ana, ben)
        try await world.befriend(ana, cleo)
        await #expect(throws: BurrowError.notAllowed) { try await ben.live.calls.join(.pair(cleo.peer.person)) }
        let group = try await ana.chat.groups.create(name: "Trio", members: [GroupMember(person: ben.peer.person, role: .member), GroupMember(person: cleo.peer.person, role: .member)])
        let scope = Scope.group(group)
        for node in [ben, cleo] {
            try await until { await MainActor.run { node.directory.groups[group]?.members.count == 3 } }
        }
        let atAna = VoiceView(try await ana.live.calls.join(scope))
        let atBen = VoiceView(try await ben.live.calls.join(scope))
        let atCleo = VoiceView(try await cleo.live.calls.join(scope))
        #expect(try await eventually { atAna.present.count == 3 && atBen.present.count == 3 && atCleo.present.count == 3 })
        atCleo.say(4)
        #expect(try await eventually { atAna.numbers(from: cleo.peer) == [4] && atBen.numbers(from: cleo.peer) == [4] })
        try await ana.chat.groups.remove(cleo.peer.person, from: group)
        #expect(try await eventually { atCleo.isOver && !atAna.present.contains(cleo.peer) && !atBen.present.contains(cleo.peer) })
        #expect(!atAna.isOver && !atBen.isOver)
    }
}
