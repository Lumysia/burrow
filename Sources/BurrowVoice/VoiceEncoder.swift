import BurrowCore
import Foundation

public final class VoiceEncoder {
    public var isMuted = false

    private let encoder: FrameEncoder

    public init() throws(BurrowError) {
        encoder = try FrameEncoder(.voice)
    }

    public func add(_ samples: UnsafeBufferPointer<Float>) -> [VoiceFrame] {
        encoder.add(samples, isMuted: isMuted).map { frame in
            let level = frame.power > 0 ? 127 + 10 * log10(frame.power) : 0
            return VoiceFrame(number: frame.number, loudness: UInt8(min(max(level, 0), 127)), bytes: frame.bytes)
        }
    }
}
