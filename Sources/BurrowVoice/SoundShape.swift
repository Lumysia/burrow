import BurrowCore
import COpus

struct SoundShape: Sendable {
    static let voice = SoundShape(channels: 1, application: OPUS_APPLICATION_VOIP, bitrate: 32_000, packetBytes: 400)
    static let game = SoundShape(channels: 2, application: OPUS_APPLICATION_AUDIO, bitrate: 128_000, packetBytes: Limits.soundBytes)

    let channels: Int
    let application: Int32
    let bitrate: Int32
    let packetBytes: Int

    var frameValues: Int { VoiceFormat.frameSamples * channels }
}
