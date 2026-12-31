import BurrowCore
@testable import BurrowVoice
import Foundation
import Testing

struct VoiceTests {
    let peer = PeerDevice(person: .random(), device: .random())

    func voice(_ frames: Int) -> [Float] {
        var phase: Float = 0
        return (0..<frames * VoiceFormat.frameSamples).map { index in
            phase += (130 + 25 * sin(Float(index % 16_000) / 16_000 * 2 * .pi)) / Float(VoiceFormat.sampleRate)
            phase -= phase.rounded(.down)
            return (1...24).reduce(Float(0)) { $0 + sin(2 * .pi * phase * Float($1)) / Float($1 + 2) } * 0.55
        }
    }

    func encoded(_ frames: Int) throws -> [VoiceFrame] {
        let encoder = try VoiceEncoder()
        return voice(frames).withUnsafeBufferPointer { encoder.add($0) }
    }

    func listen(_ frames: [VoiceFrame], seconds: Double, arrival: (Int) -> Double?) -> (sound: [Float], quiet: Int, mixer: VoiceMixer) {
        let mixer = VoiceMixer()
        var arriving = frames.enumerated().compactMap { index, frame in arrival(index).map { (at: Double(index) * 0.02 + $0, frame: frame) } }.sorted { $0.at < $1.at }
        var sound: [Float] = []
        var quiet = 0
        for step in 0..<Int(seconds * 100) {
            let now = Double(step) * 0.01
            while let first = arriving.first, first.at <= now {
                mixer.receive(VoicePacket(from: peer, frame: first.frame), at: first.at)
                arriving.removeFirst()
            }
            var output = [Float](repeating: 1, count: 480)
            output.withUnsafeMutableBufferPointer { mixer.render(into: $0, at: now) }
            if now > 1, power(output) < 0.005 { quiet += 1 }
            sound += output
        }
        return (sound, quiet, mixer)
    }

    func power(_ samples: some Collection<Float>) -> Float {
        samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))
    }

    @Test func aFrameIsAlwaysTheSameSizeAndMutingKeepsCounting() throws {
        let encoder = try VoiceEncoder()
        let loud = voice(3).dropLast(100).withContiguousStorageIfAvailable { encoder.add($0) } ?? []
        #expect(loud.map(\.number) == [1, 2])
        encoder.isMuted = true
        #expect(voice(4).withUnsafeBufferPointer { encoder.add($0) }.isEmpty)
        encoder.isMuted = false
        let silent = [Float](repeating: 0, count: 1_920).withUnsafeBufferPointer { encoder.add($0) }
        #expect(silent.map(\.number) == [7, 8] && silent.allSatisfy { $0.loudness == 0 })
        #expect(Set((loud + silent).map(\.bytes.count)) == [80])
        #expect((110...118).contains(loud[1].loudness))
    }

    @Test func theSpeakerKnowsWhetherTheyAreHeard() throws {
        let encoder = try VoiceEncoder()
        _ = [Float](repeating: 0, count: 1_920).withUnsafeBufferPointer { encoder.add($0) }
        #expect(!encoder.isSpeaking(at: .now))
        _ = voice(3).withUnsafeBufferPointer { encoder.add($0) }
        #expect(encoder.isSpeaking(at: .now - .milliseconds(1)) && !encoder.isSpeaking(at: .now + .milliseconds(400)))
        encoder.isMuted = true
        #expect(!encoder.isSpeaking(at: .now - .milliseconds(1)))
    }

    @Test(arguments: [100, 480, 861, 1_024]) func nothingSaidWhileMutedIsSent(chunk: Int) throws {
        let encoder = try VoiceEncoder()
        let said = voice(6)
        for start in stride(from: 0, to: said.count - chunk, by: chunk) {
            encoder.isMuted = start > 1_000
            said[start..<start + chunk].withUnsafeBufferPointer { _ = encoder.add($0) }
        }
        encoder.isMuted = false
        let after = [Float](repeating: 0, count: 960).withUnsafeBufferPointer { encoder.add($0) }
        #expect(after.map(\.loudness) == [0])
    }

    @Test func aSteadyLinePlaysWithoutGapsAndSaysWhoSpeaks() throws {
        let heard = listen(try encoded(250), seconds: 4.9) { _ in 0.05 }
        #expect(heard.quiet == 0)
        #expect(heard.mixer.speaking(at: 4.9) == [peer] && heard.mixer.speaking(at: 6).isEmpty)
        #expect(power(heard.sound[..<2_400]) == 0 && power(heard.sound[5_760..<9_600]) > 0.02)
    }

    @Test func lostAndLateFramesLeaveNoHoles() throws {
        var random = SeededGenerator(seed: 7)
        let delays = (0..<500).map { _ in Double.random(in: 0..<1, using: &random) < 0.05 ? nil : 0.05 + Double.random(in: 0..<0.08, using: &random) }
        let quiet = listen(try encoded(500), seconds: 9.9) { delays[$0] }.quiet
        #expect(quiet < 5)
    }

    @Test func aStalledLineCatchesUpAgain() throws {
        let frames = try encoded(600)
        var speaker = try #require(SpeakerBuffer())
        var pending = frames.enumerated().map { (at: Double($0) * 0.02 + ((100..<115).contains($0) ? Double(115 - $0) * 0.02 : 0), frame: $1) }
        var produced = 0
        for step in 0..<1_150 {
            let now = Double(step) * 0.01
            while let first = pending.first, first.at <= now {
                speaker.add(first.frame, at: first.at)
                pending.removeFirst()
            }
            var output = [Float](repeating: 0, count: 480)
            output.withUnsafeMutableBufferPointer { output in speaker.mix(into: output, at: now) }
            produced += output.contains { $0 != 0 } ? 1 : 0
        }
        #expect(speaker.target < 0.05 && speaker.waiting < 0.08)
        #expect(produced > 1_100)
    }

    @Test func playbackThatWasPausedStartsAgainAtTheNewestSound() throws {
        let frames = try encoded(300)
        var speaker = try #require(SpeakerBuffer())
        for (index, frame) in frames.enumerated() { speaker.add(frame, at: Double(index) * 0.02) }
        #expect(speaker.waiting <= Double(SpeakerBuffer.heldFrames) * 0.02)
        var output = [Float](repeating: 0, count: 480)
        output.withUnsafeMutableBufferPointer { speaker.mix(into: $0, at: 6) }
        #expect(output.contains { $0 != 0 } && speaker.waiting < speaker.target + SpeakerBuffer.behind)
    }

    @Test func nothingPilesUpWhilePlaybackIsPaused() throws {
        let frame = VoiceFrame(number: 1, loudness: 50, bytes: Data(count: 80))
        let (mixer, player) = (VoiceMixer(), GameSoundPlayer())
        for number in 0..<10_000 {
            let now = Double(number) * 0.02
            mixer.receive(VoicePacket(from: peer, frame: VoiceFrame(number: UInt32(number), loudness: frame.loudness, bytes: frame.bytes)), at: now)
            player.receive(GameSound(number: UInt32(number), time: 0, bytes: frame.bytes), at: now)
        }
        #expect(mixer.arrivals.withLock(\.count) <= 2 * VoiceMixer.waiting)
        #expect(player.arrivals.withLock(\.count) <= 2 * SpeakerBuffer.heldFrames)
    }

    @Test func aLostFrameIsFilledOnce() throws {
        let frames = try encoded(12)
        var speaker = try #require(SpeakerBuffer())
        var output = [Float](repeating: 0, count: VoiceFormat.frameSamples)
        for (index, frame) in frames[..<10].enumerated() { speaker.add(frame, at: Double(index) * 0.02) }
        for step in 0..<12 { output.withUnsafeMutableBufferPointer { speaker.mix(into: $0, at: 0.2 + Double(step) * 0.02) } }
        #expect(speaker.waiting < VoiceFormat.frameSeconds && output.contains { $0 != 0 })
        speaker.add(frames[11], at: 0.44)
        output.withUnsafeMutableBufferPointer { speaker.mix(into: $0, at: 0.44) }
        #expect(speaker.waiting < VoiceFormat.frameSeconds)
    }

    @Test func speechAfterAPauseStartsAgainAndBrokenFramesDoNoHarm() throws {
        let frames = try encoded(400)
        let heard = listen(frames, seconds: 7.9) { (100..<300).contains($0) ? nil : 0.02 }
        #expect(power(heard.sound[(3 * 48_000)..<(5 * 48_000)]) < 0.0001 && power(heard.sound[(7 * 48_000)..<(7 * 48_000 + 9_600)]) > 0.02)
        let mixer = VoiceMixer()
        let numbers: [UInt32] = [.max, 0, 5, .max - 1, 1 << 31]
        for (index, number) in numbers.enumerated() {
            mixer.receive(VoicePacket(from: peer, frame: VoiceFrame(number: number, loudness: 255, bytes: Data(repeating: UInt8(index * 50), count: index * 90))), at: Double(index) * 0.02)
            var output = [Float](repeating: 0, count: 4_096)
            output.withUnsafeMutableBufferPointer { mixer.render(into: $0, at: Double(index) * 0.02 + 0.5) }
            #expect(output.allSatisfy { abs($0) <= 1 })
        }
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}
