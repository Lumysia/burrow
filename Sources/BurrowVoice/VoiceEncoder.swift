import BurrowCore
import Foundation

public final class VoiceEncoder {
    public var isMuted = false {
        didSet { if isMuted { spoke = nil } }
    }

    /// Whether this voice is heard now, by the same measure as `VoiceMixer.speaking`.
    public var isSpeaking: Bool { isSpeaking(at: .now) }

    private let encoder: FrameEncoder
    private var spoke: ContinuousClock.Instant?

    public init() throws(BurrowError) {
        encoder = try FrameEncoder(.voice)
    }

    public func add(_ samples: UnsafeBufferPointer<Float>) -> [VoiceFrame] {
        let frames = encoder.add(samples, isMuted: isMuted).map { frame in
            let level = frame.power > 0 ? 127 + 10 * log10(frame.power) : 0
            return VoiceFrame(number: frame.number, loudness: UInt8(min(max(level, 0), 127)), bytes: frame.bytes)
        }
        if frames.contains(where: { $0.loudness >= VoiceFormat.audible }) { spoke = .now }
        return frames
    }

    func isSpeaking(at now: ContinuousClock.Instant) -> Bool {
        spoke.map { now - $0 < .seconds(VoiceFormat.speakingFor) } ?? false
    }
}
