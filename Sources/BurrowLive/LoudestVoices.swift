import Foundation

struct VoicePace {
    static let framesPerSecond = 75.0
    static let burst = 30.0

    private var left = burst
    private var counted: ContinuousClock.Instant?

    mutating func allows(at now: ContinuousClock.Instant) -> Bool {
        if let counted { left = min(Self.burst, left + (now - counted) / .seconds(1) * Self.framesPerSecond) }
        counted = now
        guard left >= 1 else { return false }
        left -= 1
        return true
    }
}

struct LoudestVoices {
    static let places = 4
    static let hold: Duration = .milliseconds(400)
    static let margin = 6
    static let fade = 2

    private var held: [UInt16: (level: Int, heard: ContinuousClock.Instant)] = [:]

    mutating func passes(_ slot: UInt16, loudness: UInt8, at now: ContinuousClock.Instant) -> Bool {
        held = held.filter { now - $0.value.heard < Self.hold }
        let loudness = Int(loudness)
        if let place = held[slot] {
            held[slot] = (max(loudness, place.level - Self.fade), now)
            return true
        }
        if held.count >= Self.places {
            guard let quietest = held.min(by: { $0.value.level < $1.value.level }), loudness >= quietest.value.level + Self.margin else { return false }
            held[quietest.key] = nil
        }
        held[slot] = (loudness, now)
        return true
    }

    mutating func remove(_ slot: UInt16) {
        held[slot] = nil
    }
}
