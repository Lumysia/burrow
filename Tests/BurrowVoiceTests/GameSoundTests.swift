import BurrowCore
@testable import BurrowVoice
import Foundation
import Testing

struct GameSoundTests {
    func music(_ frames: Int) -> [Float] {
        (0..<frames * VoiceFormat.frameSamples).flatMap { index in
            let second = Float(index) / Float(VoiceFormat.sampleRate)
            return [0.4 * sin(2 * .pi * 440 * second), 0.4 * sin(2 * .pi * 3_000 * second)]
        }
    }

    func crossings(_ samples: some Sequence<Float>) -> Int {
        var last: Float = 0
        return samples.reduce(0) { count, sample in
            defer { last = sample }
            return count + (last < 0 && sample >= 0 ? 1 : 0)
        }
    }

    func heard(_ sounds: [GameSound], seconds: Double, arrival: (Int) -> Double?) -> [Float] {
        let player = GameSoundPlayer()
        var arriving = sounds.enumerated().compactMap { index, sound in arrival(index).map { (at: Double(index) * 0.02 + $0, sound: sound) } }.sorted { $0.at < $1.at }
        return (0..<Int(seconds * 100)).flatMap { step in
            let now = Double(step) * 0.01
            while let first = arriving.first, first.at <= now {
                player.receive(first.sound, at: first.at)
                arriving.removeFirst()
            }
            var output = [Float](repeating: 1, count: 960)
            output.withUnsafeMutableBufferPointer { player.render(into: $0, at: now) }
            return output
        }
    }

    @Test func framesFitTheLineAndCarryTheTimeTheirFirstSampleWasPlayed() throws {
        let encoder = try GameSoundEncoder()
        let first = music(3).dropLast(960).withContiguousStorageIfAvailable { encoder.add($0, at: 1_000) } ?? []
        let second = music(1).withUnsafeBufferPointer { encoder.add($0, at: 1_050) }
        #expect(first.map(\.time) == [1_000, 1_020] && second.map(\.time) == [1_040])
        #expect((first + second).map(\.number) == [1, 2, 3])
        #expect((first + second).allSatisfy { $0.bytes.count <= Limits.soundBytes })
    }

    @Test func leftAndRightStayApartOverAShakyLine() throws {
        var random = SeededGenerator(seed: 3)
        let sounds = try music(250).withUnsafeBufferPointer { try GameSoundEncoder().add($0, at: 0) }
        let delays = sounds.map { _ in Double.random(in: 0..<1, using: &random) < 0.03 ? nil : 0.05 + Double.random(in: 0..<0.06, using: &random) }
        let output = heard(sounds, seconds: 4.9) { delays[$0] }.suffix(3 * 2 * VoiceFormat.sampleRate)
        let left = stride(from: output.startIndex, to: output.endIndex, by: 2).map { output[$0] }
        let right = stride(from: output.startIndex + 1, to: output.endIndex, by: 2).map { output[$0] }
        #expect((1_250...1_390).contains(crossings(left)))
        #expect((8_700...9_300).contains(crossings(right)))
        #expect(output.allSatisfy { abs($0) <= 1 })
    }
}
