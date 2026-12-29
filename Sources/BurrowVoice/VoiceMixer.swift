import BurrowCore
import COpus
import Foundation
import Synchronization

public final class VoiceMixer: Sendable {
    static let speakers = 16
    static let forgotten = 10.0
    static let speakingFor = 0.3

    private struct State {
        var speakers: [PeerDevice: SpeakerBuffer] = [:]
        var clipping: Float = 0
    }

    private let state = Mutex(State())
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
        state.withLock { state in Set(state.speakers.filter { now - $0.value.spoke < Self.speakingFor }.keys) }
    }

    func receive(_ packet: VoicePacket, at now: Double) {
        state.withLock { state in
            if state.speakers[packet.from] == nil {
                state.speakers = state.speakers.filter { now - $0.value.heard < Self.forgotten }
                guard state.speakers.count < Self.speakers else { return }
                state.speakers[packet.from] = SpeakerBuffer()
            }
            state.speakers[packet.from]?.add(packet.frame, at: now)
        }
    }

    func render(into output: UnsafeMutableBufferPointer<Float>, at now: Double) {
        output.update(repeating: 0)
        guard let samples = output.baseAddress else { return }
        state.withLock { state in
            for peer in state.speakers.keys { state.speakers[peer]?.mix(into: output, at: now) }
            opus_pcm_soft_clip(samples, Int32(output.count), 1, &state.clipping)
        }
    }
}
