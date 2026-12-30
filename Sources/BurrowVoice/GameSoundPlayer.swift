import BurrowCore
import COpus
import Synchronization

public final class GameSoundPlayer: Sendable {
    private struct Playout {
        var buffer = SpeakerBuffer(.game)
        var clipping = [Float](repeating: 0, count: SoundShape.game.channels)
    }

    private let arrivals = Mutex<[(sound: GameSound, at: Double)]>([])
    private let playout = Mutex(Playout())
    private let start = ContinuousClock.now

    public init() {}

    public func receive(_ sound: GameSound) {
        receive(sound, at: now)
    }

    public func render(into output: UnsafeMutableBufferPointer<Float>) {
        render(into: output, at: now)
    }

    private var now: Double { (ContinuousClock.now - start) / .seconds(1) }

    func receive(_ sound: GameSound, at now: Double) {
        arrivals.withLock { arrivals in
            if arrivals.count >= 2 * SpeakerBuffer.heldFrames { arrivals.removeFirst(arrivals.count - SpeakerBuffer.heldFrames) }
            arrivals.append((sound, now))
        }
    }

    func render(into output: UnsafeMutableBufferPointer<Float>, at now: Double) {
        output.update(repeating: 0)
        guard let samples = output.baseAddress else { return }
        var arrived: [(sound: GameSound, at: Double)] = []
        _ = arrivals.withLockIfAvailable { swap(&$0, &arrived) }
        playout.withLock { playout in
            for (sound, at) in arrived { playout.buffer?.add(sound.number, sound.bytes, at: at) }
            playout.buffer?.mix(into: output, at: now)
            let channels = playout.clipping.count
            opus_pcm_soft_clip(samples, Int32(output.count / channels), Int32(channels), &playout.clipping)
        }
    }
}
