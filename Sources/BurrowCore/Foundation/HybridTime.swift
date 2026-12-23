import Foundation
import Synchronization

package struct HybridTime: Hashable, Comparable, Sendable, Codable {
    package let milliseconds: UInt64
    package let counter: UInt32
    package let device: DeviceID

    package init(milliseconds: UInt64, counter: UInt32, device: DeviceID) {
        self.milliseconds = milliseconds
        self.counter = counter
        self.device = device
    }

    package var date: Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

    package func shown(at now: UInt64) -> HybridTime {
        milliseconds <= now || milliseconds - now <= HybridClock.maximumLead ? self : HybridTime(milliseconds: now, counter: counter, device: device)
    }

    package static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.milliseconds, lhs.counter, lhs.device) < (rhs.milliseconds, rhs.counter, rhs.device)
    }
}

package enum ClockError: Error, Equatable {
    case tooFarAhead
}

package final class HybridClock: Sendable {
    package static let maximumLead: UInt64 = 5 * 60 * 1000

    private let device: DeviceID
    private let wall: @Sendable () -> UInt64
    private let last: Mutex<(milliseconds: UInt64, counter: UInt32)>

    package init(device: DeviceID, wall: @escaping @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }) {
        self.device = device
        self.wall = wall
        last = Mutex((0, 0))
    }

    package func now() -> HybridTime {
        let wall = wall()
        return last.withLock { last in
            if wall > last.milliseconds {
                last = (wall, 0)
            } else if last.counter == .max {
                last = (last.milliseconds + 1, 0)
            } else {
                last.counter += 1
            }
            return HybridTime(milliseconds: last.milliseconds, counter: last.counter, device: device)
        }
    }

    package func shown(_ remote: HybridTime) -> HybridTime {
        remote.shown(at: wall())
    }

    package func witness(_ remote: HybridTime) throws(ClockError) {
        let wall = wall()
        guard remote.milliseconds <= wall + Self.maximumLead else { throw .tooFarAhead }
        last.withLock { last in
            if remote.milliseconds > last.milliseconds {
                last = (remote.milliseconds, remote.counter)
            } else if remote.milliseconds == last.milliseconds {
                last.counter = max(last.counter, remote.counter)
            }
        }
    }
}
