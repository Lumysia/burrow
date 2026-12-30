enum Stretch {
    static let shortest = 120
    static let longest = 480

    static func shorten(_ samples: [Float], channels: Int = 1) -> [Float] {
        let period = period(of: samples, channels) * channels
        let joined = (0..<period).map { index in
            let share = Float(index / channels * channels) / Float(period)
            return samples[index] * (1 - share) + samples[index + period] * share
        }
        return joined + samples[(2 * period)...]
    }

    static func lengthen(_ samples: [Float], channels: Int = 1) -> [Float] {
        let period = period(of: samples, channels) * channels
        let joined = (0..<period).map { index in
            let share = Float(index / channels * channels) / Float(period)
            return samples[index + period] * (1 - share) + samples[index] * share
        }
        return samples[..<period] + joined + samples[period...]
    }

    private static func period(of samples: [Float], _ channels: Int) -> Int {
        guard channels > 1 else { return period(of: samples) }
        return period(of: stride(from: 0, to: samples.count, by: channels).map { start in samples[start..<start + channels].reduce(0, +) })
    }

    private static func period(of samples: [Float]) -> Int {
        var best = (period: shortest, likeness: -Float.infinity)
        for period in stride(from: shortest, through: longest, by: 4) {
            var (product, first, second) = (Float(0), Float(1e-9), Float(1e-9))
            for index in stride(from: 0, to: samples.count - longest, by: 4) {
                let (one, other) = (samples[index], samples[index + period])
                product += one * other
                first += one * one
                second += other * other
            }
            let likeness = product / (first * second).squareRoot()
            if likeness > best.likeness { best = (period, likeness) }
        }
        return best.period
    }
}
