import BurrowCore
@testable import BurrowLive
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

final class VoiceView: Sendable {
    let line: any VoiceLine
    let people = Mutex<[VoicePerson]>([])
    let packets = Mutex<[VoicePacket]>([])
    let ended = Mutex(false)

    init(_ line: any VoiceLine) {
        self.line = line
        let (people, packets) = (line.people, line.packets)
        Task {
            for await list in people { self.people.withLock { $0 = list } }
            ended.withLock { $0 = true }
        }
        Task { for await packet in packets { self.packets.withLock { $0.append(packet) } } }
    }

    var present: [PeerDevice] { people.withLock { $0.map(\.peer) } }
    var isOver: Bool { ended.withLock { $0 } }

    func person(_ peer: PeerDevice) -> VoicePerson? {
        people.withLock { $0.first { $0.peer == peer } }
    }

    func numbers(from peer: PeerDevice) -> [UInt32] {
        packets.withLock { $0.filter { $0.from == peer }.map(\.frame.number) }
    }

    func say(_ number: UInt32) {
        line.send(VoiceFrame(number: number, loudness: 90, bytes: Data([1, 2, 3])))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct RoomVoiceTests {
    @Test func everyoneInVoiceHearsTheOthersThroughTheHost() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        let room = try await ana.live.openRoom(access: .inviteOnly, guestLimit: nil)
        let atBen = try await ben.live.join(room.ticket)
        let atCleo = try await cleo.live.join(room.ticket)
        let host = VoiceView(try await room.joinVoice())
        let benVoice = VoiceView(try await atBen.joinVoice())
        let cleoVoice = VoiceView(try await atCleo.joinVoice())
        let everyone = [ana.peer, ben.peer, cleo.peer]
        #expect(try await eventually { host.present == everyone && benVoice.present == everyone && cleoVoice.present == everyone })

        benVoice.say(1)
        host.say(7)
        #expect(try await eventually { host.numbers(from: ben.peer) == [1] && cleoVoice.numbers(from: ben.peer) == [1] })
        #expect(try await eventually { benVoice.numbers(from: ana.peer) == [7] && cleoVoice.numbers(from: ana.peer) == [7] })
        #expect(cleoVoice.packets.withLock { $0.first { $0.from == ben.peer }?.frame } == VoiceFrame(number: 1, loudness: 90, bytes: Data([1, 2, 3])))
        #expect(benVoice.numbers(from: ben.peer).isEmpty)

        benVoice.line.setMuted(true)
        benVoice.say(2)
        #expect(try await eventually { cleoVoice.person(ben.peer)?.isMuted == true })
        benVoice.line.setMuted(false)
        #expect(try await eventually { cleoVoice.person(ben.peer)?.isMuted == false })
        await room.silence(cleo.peer, true)
        #expect(try await eventually { benVoice.person(cleo.peer)?.isSilenced == true })
        cleoVoice.say(1)
        await atCleo.block(ben.peer)
        benVoice.say(3)
        #expect(try await eventually { host.numbers(from: ben.peer) == [1, 3] })
        host.say(8)
        #expect(try await eventually { cleoVoice.numbers(from: ana.peer) == [7, 8] })
        #expect(cleoVoice.numbers(from: ben.peer) == [1] && host.numbers(from: cleo.peer).isEmpty)

        await benVoice.line.leave()
        #expect(try await eventually { benVoice.isOver && host.present == [ana.peer, cleo.peer] && cleoVoice.present == [ana.peer, cleo.peer] })
        await room.remove(cleo.peer)
        #expect(try await eventually { cleoVoice.isOver && host.present == [ana.peer] })
    }

    @Test func voiceComesBackAfterADropAndEndsWhenTheHostTurnsItOff() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let room = try await ana.live.openRoom(access: .inviteOnly, guestLimit: nil)
        let atBen = try await ben.live.join(room.ticket)
        let host = VoiceView(try await room.joinVoice())
        let benVoice = VoiceView(try await atBen.joinVoice())
        #expect(try await eventually { host.present == [ana.peer, ben.peer] })
        await ben.setOnline(false)
        #expect(try await eventually { host.present == [ana.peer] })
        benVoice.line.setMuted(true)
        await ben.setOnline(true)
        #expect(try await eventually { host.person(ben.peer)?.isMuted == true })
        host.say(1)
        #expect(try await eventually { benVoice.numbers(from: ana.peer) == [1] })

        await room.setVoiceAllowed(false)
        #expect(try await eventually { host.isOver && benVoice.isOver })
        await #expect(throws: BurrowError.notAllowed) { try await atBen.joinVoice() }
        await room.setVoiceAllowed(true)
        _ = try await atBen.joinVoice()
    }

    @Test func aPublicRoomStartsWithoutVoice() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let room = try await ana.live.openPublicRoom(topics: [RoomTopic(bytes: Data("racer".utf8))], details: Data(), guestLimit: nil)
        await #expect(throws: BurrowError.notAllowed) { try await room.joinVoice() }
        await room.setVoiceAllowed(true)
        _ = try await room.joinVoice()
        await room.close()
    }

    @Test func onlyTheLoudestVoicesPass() {
        var voices = LoudestVoices()
        let start = ContinuousClock.now
        let first = (UInt16(1)...4).map { voices.passes($0, loudness: 60 + UInt8($0), at: start) }
        let turns: [(slot: UInt16, loudness: UInt8, after: Duration)] = [(5, 66, .zero), (5, 67, .zero), (1, 61, .zero), (1, 0, LoudestVoices.hold)]
        let later = turns.map { voices.passes($0.slot, loudness: $0.loudness, at: start + $0.after) }
        #expect(first == [true, true, true, true])
        #expect(later == [false, true, false, true])
    }

    @Test func aSpeakerCantSendFasterThanSpeech() {
        var pace = VoicePace()
        let start = ContinuousClock.now
        let atOnce = (0..<100).count { _ in pace.allows(at: start) }
        let later = (0..<100).count { _ in pace.allows(at: start + .milliseconds(200)) }
        #expect(atOnce == 30 && later == 15)
    }

    @Test func aVoiceDatagramReadsBackAndABrokenOneIsDropped() {
        let frame = VoiceFrame(number: 0x0102_0304, loudness: 127, bytes: Data(repeating: 9, count: VoiceFrame.payloadLimit))
        let bytes = frame.datagram(from: 0x0506)
        #expect(bytes.prefix(8) == Data([1, 5, 6, 1, 2, 3, 4, 127]))
        #expect(VoiceFrame.split(bytes)?.slot == 0x0506 && VoiceFrame.split(bytes)?.frame == frame)
        #expect(VoiceFrame.split(bytes + [0]) == nil && VoiceFrame.split(bytes.prefix(7)) == nil && VoiceFrame.split(Data([2]) + bytes.dropFirst()) == nil)
    }
}
