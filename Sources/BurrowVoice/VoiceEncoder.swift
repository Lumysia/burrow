import BurrowCore
import COpus
import Foundation

public final class VoiceEncoder {
    public var isMuted = false

    private let opus: OpaquePointer
    private var waiting: [Float] = []
    private var number: UInt32 = 0
    private var packet = [UInt8](repeating: 0, count: VoiceFormat.packetBytes)

    public init() throws(BurrowError) {
        var status: Int32 = OPUS_OK
        guard let opus = opus_encoder_create(Int32(VoiceFormat.sampleRate), 1, OPUS_APPLICATION_VOIP, &status) else { throw .invalid }
        guard burrow_voice_configure(opus, VoiceFormat.bitrate, VoiceFormat.complexity, VoiceFormat.expectedLoss) == OPUS_OK else {
            opus_encoder_destroy(opus)
            throw .invalid
        }
        self.opus = opus
        waiting.reserveCapacity(VoiceFormat.frameSamples * 8)
    }

    deinit {
        opus_encoder_destroy(opus)
    }

    public func add(_ samples: UnsafeBufferPointer<Float>) -> [VoiceFrame] {
        if isMuted {
            waiting = [Float](repeating: 0, count: waiting.count + samples.count)
        } else {
            waiting.append(contentsOf: samples)
        }
        var frames: [VoiceFrame] = []
        var start = 0
        while waiting.count - start >= VoiceFormat.frameSamples {
            defer { start += VoiceFormat.frameSamples }
            number &+= 1
            if !isMuted, let frame = encode(waiting[start..<start + VoiceFormat.frameSamples]) { frames.append(frame) }
        }
        waiting.removeFirst(start)
        return frames
    }

    private func encode(_ samples: ArraySlice<Float>) -> VoiceFrame? {
        let count = samples.withUnsafeBufferPointer { samples in
            samples.baseAddress.map { opus_encode_float(opus, $0, Int32(VoiceFormat.frameSamples), &packet, Int32(packet.count)) } ?? 0
        }
        guard count > 0 else { return nil }
        let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        let level = power > 0 ? 127 + 10 * log10(power) : 0
        return VoiceFrame(number: number, loudness: UInt8(min(max(level, 0), 127)), bytes: Data(packet.prefix(Int(count))))
    }
}
