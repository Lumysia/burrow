import COpus
import Foundation

final class FrameDecoder: @unchecked Sendable {
    private let opus: OpaquePointer
    private let channels: Int

    init?(_ shape: SoundShape) {
        var status: Int32 = OPUS_OK
        guard let opus = opus_decoder_create(Int32(VoiceFormat.sampleRate), Int32(shape.channels), &status) else { return nil }
        channels = shape.channels
        self.opus = opus
    }

    deinit {
        opus_decoder_destroy(opus)
    }

    func decode(_ bytes: Data?, into samples: inout [Float]) -> Int {
        let room = Int32(samples.count / channels)
        let count = if let bytes, !bytes.isEmpty {
            [UInt8](bytes).withUnsafeBufferPointer { opus_decode_float(opus, $0.baseAddress, Int32($0.count), &samples, room, 0) }
        } else {
            opus_decode_float(opus, nil, 0, &samples, room, 0)
        }
        return Int(max(count, 0)) * channels
    }
}
