import Foundation
import Synchronization
#if canImport(os)
import os
#endif

public protocol BurrowLogSink: Sendable {
    func write(area: String, line: String, problem: Bool)
}

public enum BurrowLog {
    public static let subsystem = "burrow"

    public static func send(to sink: (any BurrowLogSink)?) {
        current.withLock { $0 = sink }
    }

    static let current = Mutex<(any BurrowLogSink)?>(nil)
}

package struct Trace: Sendable {
    package enum Area: String, Sendable {
        case requests
        case relays
        case delivery
        case sync
        case link
    }

    let area: Area

    package init(_ area: Area) {
        self.area = area
    }

    package func note(_ line: String) {
        write(line, problem: false)
    }

    package func problem(_ line: String) {
        write(line, problem: true)
    }

    private func write(_ line: String, problem: Bool) {
        if let sink = BurrowLog.current.withLock({ $0 }) {
            sink.write(area: "\(BurrowLog.subsystem).\(area.rawValue)", line: line, problem: problem)
            return
        }
        #if canImport(os)
        Logger(subsystem: BurrowLog.subsystem, category: area.rawValue).log(level: problem ? .error : .info, "\(line, privacy: .public)")
        #endif
    }
}

extension ContinuousClock.Instant {
    package var millisecondsSince: Int64 {
        let (seconds, attoseconds) = (ContinuousClock.now - self).components
        return seconds * 1000 + attoseconds / 1_000_000_000_000_000
    }
}

extension PeerDevice {
    package var logCode: String { "\(person.shortCode)/\(device.bytes.prefix(2).map { String(format: "%02x", $0) }.joined())" }
}
