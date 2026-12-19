import BurrowCore
import Foundation

package enum Standing: Hashable, Sendable {
    case active
    case removed(through: UInt64?)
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
        guard case .removed(let through) = standing else { return nil }
        return through
    }
}

package struct ReaderWindows: Hashable, Sendable {
    package struct Period: Hashable, Sendable {
        package let from: [DeviceID: UInt64]
        package let through: [DeviceID: UInt64]?

        package init(from: [DeviceID: UInt64], through: [DeviceID: UInt64]?) {
            self.from = from
            self.through = through
        }

        func contains(_ sequence: UInt64, of author: DeviceID) -> Bool {
            sequence > from[author] ?? 0 && through.map { sequence <= $0[author] ?? 0 } ?? true
        }
    }

    package let periods: [Period]

    package init(periods: [Period]) {
        self.periods = periods
    }

    package func allows(_ sequence: UInt64, of author: DeviceID) -> Bool {
        periods.contains { $0.contains(sequence, of: author) }
    }
}

package protocol Membership: Sendable {
    func windows(of person: PersonID, in scope: LogScope) async -> ReaderWindows?
    func scopes() async -> [LogScope]
    func devices(in scope: LogScope) async -> [ScopeDevice]
    func scopes(sharedWith person: PersonID) async -> [LogScope]
    func scopes(for readers: Readers) async -> [LogScope]
    func basis(of scope: LogScope) async -> Digest?
    func sealingKey(of device: PeerDevice) async -> SealingKey?
    func openingKey(for id: Digest) async -> OpeningKey?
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
