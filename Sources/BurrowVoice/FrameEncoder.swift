import BurrowCore
import COpus
import Foundation

final class FrameEncoder {
    struct Frame {
        let number: UInt32
        let power: Float
        let bytes: Data
    }

    private let shape: SoundShape
    private let opus: OpaquePointer
    private var waiting: [Float] = []
    private var number: UInt32 = 0
    private var packet: [UInt8]

    init(_ shape: SoundShape) throws(BurrowError) {
        var status: Int32 = OPUS_OK
        guard let opus = opus_encoder_create(Int32(VoiceFormat.sampleRate), Int32(shape.channels), shape.application, &status) else { throw .invalid }
        guard burrow_voice_configure(opus, shape.bitrate, VoiceFormat.complexity, VoiceFormat.expectedLoss) == OPUS_OK else {
            opus_encoder_destroy(opus)
            throw .invalid
        }
        self.shape = shape
        self.opus = opus
        packet = [UInt8](repeating: 0, count: shape.packetBytes)
        waiting.reserveCapacity(shape.frameValues * 8)
    }

    deinit {
        opus_encoder_destroy(opus)
    }

    var waitingSamples: Int { waiting.count / shape.channels }

    func add(_ samples: UnsafeBufferPointer<Float>, isMuted: Bool = false) -> [Frame] {
        if isMuted {
            waiting = [Float](repeating: 0, count: waiting.count + samples.count)
        } else {
            waiting.append(contentsOf: samples)
        }
        var frames: [Frame] = []
        var start = 0
        while waiting.count - start >= shape.frameValues {
            defer { start += shape.frameValues }
            number &+= 1
            if !isMuted, let frame = encode(waiting[start..<start + shape.frameValues]) { frames.append(frame) }
        }
        waiting.removeFirst(start)
        return frames
    }

    private func encode(_ samples: ArraySlice<Float>) -> Frame? {
        let count = samples.withUnsafeBufferPointer { samples in
            samples.baseAddress.map { opus_encode_float(opus, $0, Int32(VoiceFormat.frameSamples), &packet, Int32(packet.count)) } ?? 0
        }
        guard count > 0 else { return nil }
        let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        return Frame(number: number, power: power, bytes: Data(packet.prefix(Int(count))))
    }
}
