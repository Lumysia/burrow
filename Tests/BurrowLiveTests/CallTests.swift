import BurrowCore
@testable import BurrowLive
import BurrowNetwork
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
        try await Task.sleep(for: CallBoard.answer + .milliseconds(500))
        #expect(!atAna.isOver)
        await ben.setOnline(true)
        #expect(try await eventually { atAna.person(ben.peer)?.isMuted == true })

        await atBen.line.leave()
        #expect(try await eventually { atBen.isOver && atAna.present == [ana.peer] })
        #expect(rings.value.isEmpty && atAna.numbers(from: ben.peer) == [5])
        let calls = try await ben.chat.conversations.messages(of: [CallStart.kind], in: toAna)
        #expect(calls.map(\.sender) == [ana.peer.person])
        #expect(try await eventually { atAna.isOver })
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

    @Test func aCallDeclinedBeforeItsStartArrivesNeverRingsAndTheNextOneDoes() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let (toBen, toAna) = (Scope.pair(ben.peer.person), Scope.pair(ana.peer.person))
        let heard = Mutex(0)
        let rings = ben.live.calls.ringing
        let listening = Task { for await calls in rings where !calls.isEmpty { heard.withLock { $0 += 1 } } }
        defer { listening.cancel() }
        #expect(await ben.live.calls.standing(of: toAna) == .unknown)
        try await ben.live.calls.decline(toAna, until: Date(milliseconds: world.now + 86_400_000))
        let first = try await ana.live.calls.join(toBen)
        #expect(try await eventually { await ben.live.calls.standing(of: toAna) == .handled })
        await first.leave()
        #expect(heard.withLock { $0 } == 0)

        world.advance(seconds: 90)
        let second = try await ana.live.calls.join(toBen)
        #expect(try await eventually { heard.withLock { $0 } == 1 })
        #expect(await ben.live.calls.standing(of: toAna) == .ringing)
        await second.leave()
        #expect(try await eventually { await ben.live.calls.standing(of: toAna) == .missed })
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
        world.advance(seconds: 1)
        let onTablet = VoiceView(try await tablet.live.calls.join(toAna))
        #expect(try await eventually { atBen.isOver && atAna.present == [ana.peer, tablet.peer] && onTablet.present == [ana.peer, tablet.peer] })
    }

    @Test func movingACallNobodyAnsweredYetKeepsItRinging() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let tablet = try await world.device(of: ana)
        try await until { await tablet.relation(of: ben.peer.person) == .friend }
        let toBen = Scope.pair(ben.peer.person)
        let atAna = VoiceView(try await ana.live.calls.join(toBen))
        world.advance(seconds: 1)
        let atTablet = VoiceView(try await tablet.live.calls.join(toBen))
        #expect(try await eventually { atAna.isOver })
        try await Task.sleep(for: CallBoard.answer + .milliseconds(500))
        #expect(!atTablet.isOver)
        await atTablet.line.leave()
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

    @Test func whoCantStartACallKeepsTheOneTheyAreIn() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let group = try await ana.chat.groups.create(name: "News", members: [GroupMember(person: ben.peer.person, role: .reader)])
        try await until { await MainActor.run { ben.directory.groups[group]?.myRole == .reader } }
        let atBen = VoiceView(try await ben.live.calls.join(.pair(ana.peer.person)))
        #expect(try await eventually { atBen.present == [ben.peer] })
        let inGroup = ben.inCall(.group(group))
        await withTaskGroup(of: Void.self) { tries in
            for _ in 0..<4 {
                tries.addTask { await #expect(throws: BurrowError.notAllowed) { try await ben.live.calls.join(.group(group)) } }
            }
        }
        #expect(!atBen.isOver && inGroup.value.isEmpty)
        let atAna = VoiceView(try await ana.live.calls.join(.pair(ben.peer.person)))
        #expect(try await eventually { atAna.present.count == 2 && atBen.present.count == 2 })
    }

    @Test func aRingKeepsItsEndAndFollowsMuting() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let rings = ben.rings
        let line = try await ana.live.calls.join(.pair(ben.peer.person))
        #expect(try await eventually { rings.value.count == 1 })
        world.advance(seconds: 10)
        let end = Date(milliseconds: world.now + 60_000)
        _ = try await ana.chat.conversations.send(Draft(try CallStart.content(at: world.now + 240_000)), to: .pair(ben.peer.person))
        #expect(try await eventually { rings.value.map(\.until) == [end] })
        world.advance(seconds: 30)
        try await ben.circle.setMuted(true, ana.peer.person)
        #expect(try await eventually(.seconds(3)) { rings.value.isEmpty })
        try await ben.circle.setMuted(false, ana.peer.person)
        #expect(try await eventually(.seconds(3)) { rings.value.map(\.until) == [end] })
        await line.leave()
    }

    @Test func theFirstEightPeopleHaveTheirPlaces() {
        let peers = (0..<10).map { _ in PeerDevice(person: .random(), device: .random()) }.sorted { $0.device < $1.device }
        var joined = Dictionary(uniqueKeysWithValues: peers.enumerated().map { ($1, UInt64($0 < 7 ? 20 - $0 : 30)) })
        #expect(CallBoard.seated(joined, limit: Limits.callPeople) == Set(peers[..<8].map(\.person)))
        joined[PeerDevice(person: peers[0].person, device: .random())] = 1
        #expect(CallBoard.seated(joined, limit: Limits.callPeople) == Set(peers[..<8].map(\.person)))
        joined[peers[9]] = 2
        #expect(CallBoard.seated(joined, limit: Limits.callPeople) == Set((peers[..<7] + [peers[9]]).map(\.person)))
    }

    @Test func ofTwoWhoTakeTheLastPlaceAtOnceOneLeaves() async throws {
        let world = World.live(timing: LiveTiming(firstRetry: .milliseconds(50)), callPeople: 2)
        let ana = try await world.person(named: "Ana")
        let two = [try await world.person(named: "Ben"), try await world.person(named: "Cleo")]
        for node in two { try await world.befriend(ana, node) }
        let group = Scope.group(try await ana.chat.groups.create(name: "Trio", members: two.map { GroupMember(person: $0.peer.person, role: .member) }))
        for node in two { try await until { await MainActor.run { node.directory.groups.values.first?.members.count == 3 } } }
        let atAna = VoiceView(try await ana.live.calls.join(group))
        let seen = two.map { $0.inCall(group) }
        #expect(try await eventually { seen.allSatisfy { $0.value.map(\.peer) == [ana.peer] } })

        await world.network.setApart(true, two[0].peer, two[1].peer)
        let views = [VoiceView(try await two[0].live.calls.join(group)), VoiceView(try await two[1].live.calls.join(group))]
        let first = two[0].peer.device < two[1].peer.device ? 0 : 1
        #expect(try await eventually { atAna.present == [ana.peer, two[first].peer] && views.allSatisfy { $0.present.count == 2 } })
        await world.network.setApart(false, two[0].peer, two[1].peer)
        #expect(try await eventually { views[1 - first].isOver })
        #expect(views[1 - first].line.endedBecause == .full)
        #expect(!views[first].isOver && !atAna.isOver && atAna.present == [ana.peer, two[first].peer])

        let late = two[1 - first]
        let before = VoiceView(try await late.live.calls.join(.pair(ana.peer.person)))
        #expect(try await eventually { before.present == [late.peer] })
        await #expect(throws: BurrowError.full) { try await late.live.calls.join(group) }
        #expect(!before.isOver && before.line.endedBecause == nil)
    }

    @Test func whoWatchesACallIsToldWhenEverythingCloses() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let people = ana.live.calls.people(in: .pair(.random()))
        let watching = Task { for await _ in people {} }
        await ana.live.calls.close()
        #expect(try await within(.seconds(3)) { await watching.value } != nil)
    }
}
