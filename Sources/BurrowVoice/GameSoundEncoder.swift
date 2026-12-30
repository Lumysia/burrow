import BurrowCore

public final class GameSoundEncoder {
    private let encoder: FrameEncoder

    public init() throws(BurrowError) {
        encoder = try FrameEncoder(.game)
    }

    public func add(_ samples: UnsafeBufferPointer<Float>, at time: UInt32) -> [GameSound] {
        let perMillisecond = VoiceFormat.sampleRate / 1000
        let early = encoder.waitingSamples / perMillisecond
        return encoder.add(samples).enumerated().map { index, frame in
            let offset = index * VoiceFormat.frameSamples / perMillisecond - early
            return GameSound(number: frame.number, time: time &+ UInt32(truncatingIfNeeded: offset), bytes: frame.bytes)
        }
    }
}
