import BurrowCore
import Foundation

struct SpeakerBuffer: Sendable {
    static let heldFrames = 64
    static let longestGap = 10
    static let slack = 0.02
    static let behind = 0.2
    static let framesBetweenStretches = 5

    private(set) var heard = -Double.infinity
    private(set) var spoke = -Double.infinity
    private let decoder: VoiceDecoder
    private var clock = ArrivalClock()
    private var held: [UInt32: (frame: VoiceFrame, arrived: Double)] = [:]
    private var next: UInt32?
    private var concealed = 0
    private var sinceStretch = 0
    private var ready: [Float] = []
    private var decoded = [Float](repeating: 0, count: VoiceFormat.frameSamples)

    init?() {
        guard let decoder = VoiceDecoder() else { return nil }
        self.decoder = decoder
    }

    var target: Double { clock.target }
    var waiting: Double { Double(held.count) * VoiceFormat.frameSeconds + Double(ready.count) / Double(VoiceFormat.sampleRate) }

    mutating func add(_ frame: VoiceFrame, at now: Double) {
        if now - heard > 1 { clock.restart() }
        heard = now
        if let next, frame.number < next, next - frame.number < UInt32(Self.heldFrames) {
            return clock.arrived(frame.number, at: now)
        }
        if let known = held.keys.max(), max(known, frame.number) - min(known, frame.number) >= UInt32(Self.heldFrames) {
            held = [:]
            next = nil
            clock.restart()
        }
        clock.arrived(frame.number, at: now)
        if held[frame.number] == nil { held[frame.number] = (frame, now) }
        if held.count > Self.heldFrames, let oldest = held.keys.min() { held[oldest] = nil }
    }

    mutating func mix(into output: UnsafeMutableBufferPointer<Float>, at now: Double) {
        clock.settle()
        while ready.count < output.count {
            guard produce(at: now + Double(ready.count) / Double(VoiceFormat.sampleRate)) else { break }
        }
        let count = min(ready.count, output.count)
        for index in 0..<count { output[index] += ready[index] }
        ready.removeFirst(count)
    }

    private mutating func produce(at now: Double) -> Bool {
        guard let first = held.keys.min() else { return conceal() }
        guard let number = next, first >= number, first - number <= UInt32(Self.longestGap) else { return begin(at: now) }
        if let packet = held.removeValue(forKey: number) {
            decode(packet.frame.bytes)
            if packet.frame.loudness >= VoiceFormat.audible { spoke = now }
        } else if concealed > 0 {
            concealed -= 1
            next = number &+ 1
            return produce(at: now)
        } else {
            decode(nil)
        }
        next = number &+ 1
        concealed = 0
        fit(number, at: now)
        return true
    }

    private mutating func begin(at now: Double) -> Bool {
        held = held.filter { clock.lag(of: $0.key, at: now) <= clock.target + Self.behind }
        guard let first = held.keys.min() else { return conceal() }
        guard clock.lag(of: first, at: now) >= clock.target else { return next != nil && conceal() }
        next = first
        concealed = 0
        return produce(at: now)
    }

    private mutating func conceal() -> Bool {
        guard next != nil else { return false }
        guard concealed < Self.longestGap else {
            next = nil
            return false
        }
        concealed += 1
        decode(nil)
        ready += decoded
        return true
    }

    private mutating func fit(_ number: UInt32, at now: Double) {
        let late = clock.lag(of: number, at: now) - clock.target
        sinceStretch += 1
        let isDue = sinceStretch >= Self.framesBetweenStretches || late > Self.behind
        if isDue, late > Self.slack {
            ready += Stretch.shorten(decoded)
            sinceStretch = 0
        } else if isDue, late < -Self.slack {
            ready += Stretch.lengthen(decoded)
            sinceStretch = 0
        } else {
            ready += decoded
        }
    }

    private mutating func decode(_ bytes: Data?) {
        let count = decoder.decode(bytes, into: &decoded)
        for index in count..<decoded.count { decoded[index] = 0 }
    }
}
