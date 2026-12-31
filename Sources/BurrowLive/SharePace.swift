import BurrowCore
import Foundation

struct AskPace {
    static let shortest: Duration = .milliseconds(500)
    static let longest: Duration = .seconds(4)
    static let calm: Duration = .seconds(10)

    private var last: ContinuousClock.Instant?
    private var pause = Self.shortest

    init(askedAt last: ContinuousClock.Instant? = nil) {
        self.last = last
    }

    mutating func allows(at now: ContinuousClock.Instant) -> Bool {
        let quiet = last.map { $0.duration(to: now) }
        if let quiet, quiet < pause { return false }
        if let quiet { pause = quiet > Self.calm ? Self.shortest : min(pause * 2, Self.longest) }
        last = now
        return true
    }
}

struct ShareRate {
    static let start = 8_000_000
    static let floor = 1_000_000
    static let ceiling = 20_000_000
    static let window: Duration = .seconds(1)

    private(set) var bits = Self.start
    private var lossAt: Int?
    private var lastCut: ContinuousClock.Instant?
    private var windowStart: ContinuousClock.Instant?
    private var windowBytes = 0

    mutating func lost(at now: ContinuousClock.Instant) -> Int? {
        if let lastCut, lastCut.duration(to: now) < Self.window { return nil }
        lastCut = now
        lossAt = bits
        (windowStart, windowBytes) = (now, 0)
        return change(to: max(Self.floor, bits * 7 / 10))
    }

    mutating func sent(_ bytes: Int, at now: ContinuousClock.Instant) -> Int? {
        windowBytes += bytes
        guard let start = windowStart else {
            windowStart = now
            return nil
        }
        let span = start.duration(to: now)
        guard span >= Self.window else { return nil }
        let used = Double(windowBytes * 8) / (span / .seconds(1))
        (windowStart, windowBytes) = (now, 0)
        guard used >= Double(bits) * 0.7 else { return nil }
        if let loss = lossAt, bits > loss * 11 / 10 { lossAt = nil }
        let isNearLoss = lossAt.map { bits >= $0 * 9 / 10 } ?? false
        return change(to: min(Self.ceiling, bits + bits * (isNearLoss ? 1 : 5) / 100))
    }

    private mutating func change(to new: Int) -> Int? {
        guard new != bits else { return nil }
        bits = new
        return new
    }
}

struct PictureOrder {
    static let patience: Duration = .milliseconds(200)
    static let room = 16

    private var next: UInt32?
    private var early: [UInt32: PictureFrame] = [:]
    private var waitingSince: ContinuousClock.Instant?

    mutating func take(_ frame: PictureFrame, at now: ContinuousClock.Instant) -> (ready: [PictureFrame], isLost: Bool) {
        if frame.picture.isWhole, next.map({ frame.number >= $0 }) ?? true {
            early = early.filter { $0.key > frame.number }
            return (follow(frame, at: now), false)
        }
        guard let next else { return ([], isWaitingTooLong(for: frame, at: now)) }
        guard frame.number >= next else { return ([], false) }
        if frame.number == next { return (follow(frame, at: now), false) }
        early[frame.number] = frame
        let since = waitingSince ?? now
        waitingSince = since
        guard early.count > Self.room || since.duration(to: now) > Self.patience else { return ([], false) }
        lose()
        return ([], true)
    }

    mutating func lose() {
        self = PictureOrder()
    }

    private mutating func isWaitingTooLong(for frame: PictureFrame, at now: ContinuousClock.Instant) -> Bool {
        early[frame.number] = frame
        if early.count > Self.room, let oldest = early.keys.min() { early[oldest] = nil }
        let since = waitingSince ?? now
        let isTooLong = since.duration(to: now) > Self.patience
        waitingSince = isTooLong ? now : since
        return isTooLong
    }

    private mutating func follow(_ frame: PictureFrame, at now: ContinuousClock.Instant) -> [PictureFrame] {
        var ready = [frame]
        var number = frame.number &+ 1
        while let frame = early.removeValue(forKey: number) {
            ready.append(frame)
            number &+= 1
        }
        next = number
        waitingSince = early.isEmpty ? nil : now
        return ready
    }
}
