import COpus
import Foundation

final class VoiceDecoder: @unchecked Sendable {
    private let opus: OpaquePointer

    init?() {
        var status: Int32 = OPUS_OK
        guard let opus = opus_decoder_create(Int32(VoiceFormat.sampleRate), 1, &status) else { return nil }
        self.opus = opus
    }

    deinit {
        opus_decoder_destroy(opus)
    }

    func decode(_ bytes: Data?, into samples: inout [Float]) -> Int {
        let count = if let bytes, !bytes.isEmpty {
            [UInt8](bytes).withUnsafeBufferPointer { opus_decode_float(opus, $0.baseAddress, Int32($0.count), &samples, Int32(samples.count), 0) }
        } else {
            opus_decode_float(opus, nil, 0, &samples, Int32(samples.count), 0)
        }
        return Int(max(count, 0))
    }
}
