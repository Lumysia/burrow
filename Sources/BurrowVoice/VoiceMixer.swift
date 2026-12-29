import BurrowCore
import COpus
import Foundation
import Synchronization

public final class VoiceMixer: Sendable {
    static let speakers = 16
    static let forgotten = 10.0
    static let speakingFor = 0.3

    static let waiting = 1_024

    private struct Playout {
        var speakers: [PeerDevice: SpeakerBuffer] = [:]
        var clipping: Float = 0
    }

    private let arrivals = Mutex<[(packet: VoicePacket, at: Double)]>([])
    private let spoke = Mutex<[PeerDevice: Double]>([:])
    private let playout = Mutex(Playout())
    private let start = ContinuousClock.now

    public init() {}

    public var speaking: Set<PeerDevice> { speaking(at: now) }

    public func receive(_ packet: VoicePacket) {
        receive(packet, at: now)
    }

    public func render(into output: UnsafeMutableBufferPointer<Float>) {
        render(into: output, at: now)
    }

    private var now: Double { (ContinuousClock.now - start) / .seconds(1) }

    func speaking(at now: Double) -> Set<PeerDevice> {
        spoke.withLock { Set($0.filter { now - $0.value < Self.speakingFor }.keys) }
    }

    func receive(_ packet: VoicePacket, at now: Double) {
        arrivals.withLock { arrivals in
            if arrivals.count >= 2 * Self.waiting { arrivals.removeFirst(arrivals.count - Self.waiting) }
            arrivals.append((packet, now))
        }
    }

    func render(into output: UnsafeMutableBufferPointer<Float>, at now: Double) {
        output.update(repeating: 0)
        guard let samples = output.baseAddress else { return }
        var arrived: [(packet: VoicePacket, at: Double)] = []
        _ = arrivals.withLockIfAvailable { swap(&$0, &arrived) }
        playout.withLock { playout in
            for (packet, at) in arrived { Self.take(packet, at: at, into: &playout) }
            for peer in playout.speakers.keys { playout.speakers[peer]?.mix(into: output, at: now) }
            opus_pcm_soft_clip(samples, Int32(output.count), 1, &playout.clipping)
            _ = spoke.withLockIfAvailable { $0 = playout.speakers.mapValues(\.spoke) }
        }
    }

    private static func take(_ packet: VoicePacket, at now: Double, into playout: inout Playout) {
        if playout.speakers[packet.from] == nil {
            playout.speakers = playout.speakers.filter { now - $0.value.heard < forgotten }
            guard playout.speakers.count < speakers else { return }
            playout.speakers[packet.from] = SpeakerBuffer()
        }
        playout.speakers[packet.from]?.add(packet.frame, at: now)
    }
}
