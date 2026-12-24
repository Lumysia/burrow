import BurrowCore
import Foundation

package struct LogEnd: Hashable, Sendable, Codable {
    package let device: DeviceID
    package let sequence: UInt64
    package let head: Digest

    package init(device: DeviceID, sequence: UInt64, head: Digest) {
        self.device = device
        self.sequence = sequence
        self.head = head
    }
}

package struct LogCut: Hashable, Sendable {
    private var positions: [DeviceID: UInt64] = [:]
    private var ends: [DeviceID: LogEnd] = [:]

    package init() {}

    package mutating func extend(through positions: [DeviceID: UInt64], to ends: [LogEnd]) {
        self.positions.merge(positions, uniquingKeysWith: max)
        self.ends.merge(ends.map { ($0.device, $0) }) { $0.sequence >= $1.sequence ? $0 : $1 }
    }

    package func standing(of device: DeviceID) -> Standing {
        .removed(through: positions[device] ?? 0, end: ends[device])
    }
}

package enum Standing: Hashable, Sendable {
    case active
    case removed(through: UInt64?, end: LogEnd? = nil)
}

package struct ScopeDevice: Hashable, Sendable {
    package let peer: PeerDevice
    package let verifyingKey: VerifyingKey
    package let standing: Standing

    package init(peer: PeerDevice, verifyingKey: VerifyingKey, standing: Standing = .active) {
        self.peer = peer
        self.verifyingKey = verifyingKey
        self.standing = standing
    }

    package var isActive: Bool { standing == .active }

    package var lastSequence: UInt64? {
        guard case .removed(let through, _) = standing else { return nil }
        return through
    }

    var end: LogEnd? {
        guard case .removed(let through?, let end?) = standing, end.sequence > through else { return nil }
        return end
    }
}

package struct ReaderWindows: Hashable, Sendable {
    package struct Period: Hashable, Sendable {
        package let from: [DeviceID: UInt64]
        package let through: [DeviceID: UInt64]?
        package let closed: Set<Digest>

        package init(from: [DeviceID: UInt64], through: [DeviceID: UInt64]?, closed: Set<Digest> = []) {
            self.from = from
            self.through = through
            self.closed = closed
        }

        func covers(_ dot: Dot) -> Bool {
            dot.sequence > from[dot.device] ?? 0 && through.map { dot.sequence <= $0[dot.device] ?? 0 } ?? true
        }

        func contains(_ entry: EntryBody) -> Bool {
            covers(Dot(device: entry.author, sequence: entry.sequence)) && !(entry.basis.map(closed.contains) ?? false)
        }
    }

    package let periods: [Period]

    package init(periods: [Period]) {
        self.periods = periods
    }

    package func covers(_ dot: Dot) -> Bool {
        periods.contains { $0.covers(dot) }
    }

    package func allows(_ entry: EntryBody) -> Bool {
        periods.contains { $0.contains(entry) }
    }

    func allows(_ entry: SignedEntry) -> Bool {
        entry.decoded().map(allows) ?? false
    }
}

package protocol Membership: Sendable {
    func windows(of person: PersonID, in scope: LogScope) async -> ReaderWindows?
    func scopes() async -> [LogScope]
    func devices(in scope: LogScope) async -> [ScopeDevice]
    func owner(of device: DeviceID) async -> PersonID?
    func scopes(sharedWith person: PersonID) async -> [LogScope]
    func scopes(for readers: Readers) async -> [LogScope]
    func basis(of scope: LogScope) async -> Digest?
    func sealingKey(of device: PeerDevice) async -> SealingKey?
    func openingKey(for id: Digest) async throws(BurrowError) -> OpeningKey?
    func lists() async -> [HeldList]
    func take(list bytes: Data) async
}

package struct HeldList: Hashable, Sendable {
    package let id: Digest
    package let bytes: Data

    package init(id: Digest, bytes: Data) {
        self.id = id
        self.bytes = bytes
    }
}

extension Membership {
    package func windows(of person: PersonID, in scope: LogScope) async -> ReaderWindows? { nil }
    package func lists() async -> [HeldList] { [] }
    package func take(list bytes: Data) async {}
}
