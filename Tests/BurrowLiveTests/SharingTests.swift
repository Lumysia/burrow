import BurrowCore
@testable import BurrowLive
import BurrowTestSupport
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

final class Heard<Value: Sendable>: Sendable {
    private let state = Mutex<(values: [Value], isOver: Bool)>(([], false))

    init(_ stream: AsyncStream<Value>) {
        Task {
            for await value in stream { state.withLock { $0.values.append(value) } }
            state.withLock { $0.isOver = true }
        }
    }

    var values: [Value] { state.withLock { $0.values } }
    var isOver: Bool { state.withLock { $0.isOver } }
}

private struct Viewing {
    let line: any WatchedShare
    let pictures: Heard<GamePicture>
    let sounds: Heard<GameSound>
    let pad: Watched<Bool>

    init(_ line: any WatchedShare) {
        self.line = line
        (pictures, sounds, pad) = (Heard(line.pictures), Heard(line.sounds), Watched(false, line.hasPad))
    }

    var times: [UInt32] { pictures.values.map(\.time) }
}

private struct Sharing {
    let line: any ShareLine
    let viewers: Watched<[ShareViewer]>
    let wishes: Heard<ShareWish>
    let inputs: Heard<PadInput>

    init(_ line: any ShareLine) {
        self.line = line
        (viewers, wishes, inputs) = (Watched([], line.viewers), Heard(line.wishes), Heard(line.inputs))
    }

    var wholes: Int { wishes.values.count { $0 == .wholePicture } }

    func show(_ times: ClosedRange<UInt32>, whole: UInt32? = nil) {
        for time in times { line.send(GamePicture(time: time, isWhole: time == whole, bytes: Data([UInt8(time)]))) }
    }
}

private func offers(_ line: any VoiceLine) -> Watched<[GameShare]> { Watched([], line.shares) }

@Suite(.timeLimit(.minutes(1)))
struct SharingTests {
    @Test func aFriendInACallWatchesPlaysAndComesBackAfterADrop() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let atAna = VoiceView(try await ana.live.calls.join(.pair(ben.peer.person)))
        let atBen = VoiceView(try await ben.live.calls.join(.pair(ana.peer.person)))
        #expect(try await eventually { atAna.present.count == 2 && atBen.present.count == 2 })
        let seen = offers(atBen.line)
        let details = Data("racer".utf8)
        let game = Sharing(try atAna.line.share(details))
        #expect(try await eventually { seen.value == [GameShare(from: ana.peer, details: details, needsDirectPath: false)] })

        game.show(1...2, whole: 1)
        let view = Viewing(atBen.line.watch(ana.peer))
        #expect(try await eventually { game.viewers.value == [ShareViewer(peer: ben.peer, hasPad: false)] && game.wholes == 1 })
        game.show(3...6, whole: 4)
        game.line.send(GameSound(number: 9, time: 5, bytes: Data([7])))
        #expect(try await eventually { view.times == [4, 5, 6] && view.sounds.values == [GameSound(number: 9, time: 5, bytes: Data([7]))] })

        view.line.sendInput(Data([1]))
        game.line.setPad(ben.peer, true)
        #expect(try await eventually { view.pad.value })
        view.line.sendInput(Data([2]))
        #expect(try await eventually { game.inputs.values == [PadInput(from: ben.peer, state: Data([2])), PadInput(from: ben.peer, state: nil)] })

        await ben.setOnline(false)
        #expect(try await eventually { game.viewers.value.isEmpty && seen.value.isEmpty })
        await ben.setOnline(true)
        #expect(try await eventually { game.viewers.value.map(\.peer) == [ben.peer] && !seen.value.isEmpty })
        game.show(7...8, whole: 7)
        #expect(try await eventually { view.times == [4, 5, 6, 7, 8] })

        game.line.stop()
        #expect(try await eventually { view.pictures.isOver && seen.value.isEmpty && game.viewers.value.isEmpty })
        let again = Sharing(try atAna.line.share(details))
        #expect(try await eventually { !seen.value.isEmpty })
        let second = Viewing(atBen.line.watch(ana.peer))
        #expect(try await eventually { again.viewers.value.count == 1 })
        again.show(1...1, whole: 1)
        #expect(try await eventually { second.times == [1] })
        let nothing = Viewing(atAna.line.watch(ben.peer))
        #expect(try await eventually { nothing.pictures.isOver })
        await atAna.line.leave()
        #expect(try await eventually { again.viewers.value.isEmpty && seen.value.isEmpty })
        #expect(try await eventually { second.pictures.isOver && second.sounds.isOver })
    }

    @Test(arguments: [true, false])
    func aGuestWhoLeavesEndsTheirGameForEveryoneInTheRoom(isRemoved: Bool) async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        let room = try await ana.live.openRoom(access: .inviteOnly, guestLimit: nil)
        let (atBen, atCleo) = (try await ben.live.join(room.ticket), try await cleo.live.join(room.ticket))
        let benVoice = try await atBen.joinVoice()
        let (host, cleoVoice) = (try await room.joinVoice(), try await atCleo.joinVoice())
        let (atHost, seenByCleo) = (offers(host), offers(cleoVoice))
        let game = Sharing(try benVoice.share(Data([1])))
        #expect(try await eventually { atHost.value.count == 1 && seenByCleo.value.count == 1 })
        let views = [Viewing(host.watch(ben.peer)), Viewing(cleoVoice.watch(ben.peer))]
        #expect(try await eventually { game.viewers.value.count == 2 })
        if isRemoved { await room.remove(ben.peer) } else { await benVoice.leave() }
        #expect(try await eventually { views.allSatisfy { $0.pictures.isOver && $0.sounds.isOver } })
    }

    @Test func aGameWhosePlayerStaysAwayEnds() async throws {
        let sharer = PeerDevice(person: .random(), device: .random())
        let desk = ShareDesk(patience: .milliseconds(100)) { _ in false }
        let view = Viewing(desk.watch(sharer))
        #expect(try await eventually { view.pictures.isOver })
    }

    @Test func onlyWhoMayPlayIsHeard() async throws {
        let viewer = PeerDevice(person: .random(), device: .random())
        let game = SharedGame(details: Data()) { _ in }
        let line = Sharing(game)
        game.reach([:], present: [viewer])
        game.take(.watch(true), from: viewer)
        game.take(PadStates(number: 1, newestFirst: [Data([1])]), from: viewer)
        game.setPad(viewer, true)
        game.take(PadStates(number: 2, newestFirst: [Data([2])]), from: viewer)
        game.setPad(viewer, false)
        game.take(PadStates(number: 3, newestFirst: [Data([3])]), from: viewer)
        game.stop()
        #expect(try await eventually { line.inputs.isOver })
        #expect(line.inputs.values == [PadInput(from: viewer, state: Data([2])), PadInput(from: viewer, state: nil)])
    }

    @Test func aGuestsGameReachesTheRoomThroughTheHost() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        let room = try await ana.live.openRoom(access: .inviteOnly, guestLimit: nil)
        let (atBen, atCleo) = (try await ben.live.join(room.ticket), try await cleo.live.join(room.ticket))
        let benVoice = try await atBen.joinVoice()
        let game = Sharing(try benVoice.share(Data([1])))
        let host = try await room.joinVoice()
        let cleoVoice = try await atCleo.joinVoice()
        let (atHost, seenByCleo) = (offers(host), offers(cleoVoice))
        #expect(try await eventually { atHost.value.map(\.from) == [ben.peer] && seenByCleo.value.map(\.from) == [ben.peer] })
        let hostView = Viewing(host.watch(ben.peer))
        let cleoView = Viewing(cleoVoice.watch(ben.peer))
        #expect(try await eventually { Set(game.viewers.value.map(\.peer)) == [ana.peer, cleo.peer] })
        game.show(1...3, whole: 1)
        game.line.send(GameSound(number: 1, time: 1, bytes: Data([7])))
        #expect(try await eventually { hostView.times == [1, 2, 3] && cleoView.times == [1, 2, 3] })
        #expect(try await eventually { hostView.sounds.values.count == 1 && cleoView.sounds.values.count == 1 })

        game.line.setPad(cleo.peer, true)
        #expect(try await eventually { cleoView.pad.value && !hostView.pad.value })
        cleoView.line.sendInput(Data([3]))
        #expect(try await eventually { game.inputs.values.first == PadInput(from: cleo.peer, state: Data([3])) })
        let wholes = game.wholes
        cleoView.line.askForWholePicture()
        #expect(try await eventually { game.wholes == wholes + 1 })

        let hostGame = Sharing(try host.share(Data([2])))
        #expect(try await eventually { seenByCleo.value.count == 2 })
        let second = Viewing(cleoVoice.watch(ana.peer))
        #expect(try await eventually { hostGame.viewers.value.map(\.peer) == [cleo.peer] })
        hostGame.show(1...1, whole: 1)
        #expect(try await eventually { second.times == [1] && cleoView.times == [1, 2, 3] })
        await cleoVoice.leave()
        #expect(try await eventually { hostGame.viewers.value.isEmpty && game.viewers.value.map(\.peer) == [ana.peer] })
        game.line.stop()
        #expect(try await eventually { atHost.value.isEmpty && hostView.pictures.isOver })
    }

    @Test func overASharedRelayOnlyVoiceGoesThrough() async throws {
        let relay = "https://relay.example./"
        let world = World.live(relays: SharedRelays([URL(string: "https://relay.example")!]))
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        world.network.setRoute(.relay(relay), between: ana.peer, and: ben.peer)
        let atAna = VoiceView(try await ana.live.calls.join(.pair(ben.peer.person)))
        let atBen = VoiceView(try await ben.live.calls.join(.pair(ana.peer.person)))
        let seen = offers(atBen.line)
        let game = Sharing(try atAna.line.share(Data()))
        #expect(try await eventually { seen.value.map(\.needsDirectPath) == [true] })
        let view = Viewing(atBen.line.watch(ana.peer))
        #expect(try await eventually { game.viewers.value.count == 1 })
        game.show(1...2, whole: 1)
        atAna.say(1)
        #expect(try await eventually { atBen.numbers(from: ana.peer) == [1] })
        #expect(view.times.isEmpty)
        let wholes = game.wholes
        world.network.setRoute(.direct, between: ana.peer, and: ben.peer)
        #expect(try await eventually { seen.value.map(\.needsDirectPath) == [false] && game.wholes > wholes })
        game.show(3...4, whole: 3)
        #expect(try await eventually { view.times == [3, 4] })
    }

    @Test func picturesComeInOrderAndAfterALossOnlyFromAWholeOne() {
        var order = PictureOrder()
        let start = ContinuousClock.now
        func take(_ number: UInt32, whole: Bool = false, after: Duration = .zero) -> (numbers: [UInt32], isLost: Bool) {
            let taken = order.take(PictureFrame(number: number, picture: GamePicture(time: 0, isWhole: whole, bytes: Data([1]))), at: start + after)
            return (taken.ready.map(\.number), taken.isLost)
        }
        #expect(take(1) == ([], false))
        #expect(take(2, whole: true) == ([2], false))
        #expect(take(4) == ([], false))
        #expect(take(3) == ([3, 4], false))
        #expect(take(3) == ([], false))
        #expect(take(6) == ([], false))
        #expect(take(7, after: .milliseconds(201)) == ([], true))
        #expect(take(8, after: .milliseconds(210)) == ([], false))
        #expect(take(10, after: .milliseconds(220)) == ([], false))
        #expect(take(9, whole: true, after: .milliseconds(230)) == ([9, 10], false))
        #expect(take(12) == ([], false))
        #expect(take(11, whole: true) == ([11, 12], false))
        order.lose()
        #expect(take(20) == ([], false))
        #expect(take(21, after: .milliseconds(201)) == ([], true))
        #expect(take(22, after: .milliseconds(210)) == ([], false))
        for number in UInt32(30)..<50 { #expect(take(number, after: .milliseconds(220)) == ([], false)) }
        #expect(take(29, whole: true, after: .milliseconds(230)) == ([29], false))
        #expect(take(33, whole: true, after: .milliseconds(230)) == (Array(33..<50), false))
        #expect(take(.max, whole: true) == ([.max], false))
    }

    @Test func theBitrateFallsOnLossAndGrowsOnlyWhenUsed() {
        var rate = ShareRate()
        let start = ContinuousClock.now
        #expect(rate.lost(at: start) == 5_600_000)
        #expect(rate.lost(at: start + .milliseconds(500)) == nil)
        #expect(rate.sent(100_000, at: start + .seconds(1)) == nil)
        #expect(rate.sent(700_000, at: start + .seconds(2)) == 5_880_000)
        for second in 3...60 { _ = rate.lost(at: start + .seconds(second)) }
        #expect(rate.bits == ShareRate.floor)
        for second in 61...200 { _ = rate.sent(10_000_000, at: start + .seconds(second)) }
        #expect(rate.bits == ShareRate.ceiling)
    }

    @Test func askingAgainWaitsLongerEachTime() {
        var pace = AskPace()
        let start = ContinuousClock.now
        let asked = [0, 499, 500, 1_400, 1_500, 3_400, 3_500, 7_500, 11_400, 11_500, 22_000, 22_500].map { pace.allows(at: start + .milliseconds($0)) }
        #expect(asked == [true, false, true, false, true, false, true, true, false, true, true, true])
    }

    @Test func tracksReadBackAndBrokenOnesAreDropped() {
        let sound = GameSound(number: 0x0102_0304, time: 0x0506_0708, bytes: Data(repeating: 9, count: Limits.soundBytes))
        #expect(sound.datagram.prefix(11) == Data([2, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]))
        #expect(GameSound(datagram: sound.datagram) == sound && GameSound(datagram: sound.datagram + [0]) == nil)
        let states = PadStates(number: 5, newestFirst: [Data([1, 2]), Data(), Data(repeating: 3, count: Limits.padStateBytes)])
        let datagram = states.datagram(to: 0x0A0B)
        #expect(datagram.prefix(10) == Data([3, 10, 11, 0, 0, 0, 5, 2, 1, 2]))
        #expect(PadStates(datagram: datagram) == states && PadStates(datagram: datagram.dropLast()) == nil)
        #expect(PadStates(datagram: Data([3, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0])) == nil && PadStates(datagram: Data([3, 0, 0, 0, 0, 0, 1])) == nil)
        let frame = PictureFrame(number: 6, picture: GamePicture(time: 7, isWhole: true, bytes: Data([8])))
        #expect(frame.bytes == Data([4, 0, 0, 0, 0, 0, 6, 0, 0, 0, 7, 1, 8]))
        #expect(PictureFrame(Track.addressed(frame.bytes, to: 300)) == frame && Track.slot(of: Track.addressed(frame.bytes, to: 300)) == 300)
        #expect(PictureFrame(frame.bytes.dropLast()) == nil)
    }
}
