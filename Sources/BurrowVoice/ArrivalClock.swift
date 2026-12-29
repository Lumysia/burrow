struct ArrivalClock {
    static let remembered = 250
    static let shortest = 0.02
    static let longest = 0.4
    static let spare = 0.01

    private var offsets: [Double] = []
    private var oldest = 0
    private var isSettled = true
    private(set) var earliest = 0.0
    private(set) var target = shortest + spare

    mutating func arrived(_ number: UInt32, at now: Double) {
        let offset = now - Double(number) * VoiceFormat.frameSeconds
        if offsets.count < Self.remembered {
            offsets.append(offset)
        } else {
            offsets[oldest] = offset
            oldest = (oldest + 1) % Self.remembered
        }
        isSettled = false
    }

    mutating func settle() {
        guard !isSettled, !offsets.isEmpty else { return }
        isSettled = true
        let sorted = offsets.sorted()
        earliest = sorted[0]
        let late = sorted[(sorted.count - 1) * 97 / 100] - earliest
        target = min(max(late, Self.shortest), Self.longest) + Self.spare
    }

    func lag(of number: UInt32, at now: Double) -> Double {
        now - Double(number) * VoiceFormat.frameSeconds - earliest
    }

    mutating func restart() {
        offsets = []
        oldest = 0
    }
}
