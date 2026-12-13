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

package protocol Membership: Sendable {
    func scopes() async -> [LogScope]
    func devices(in scope: LogScope) async -> [ScopeDevice]
    func scopes(sharedWith person: PersonID) async -> [LogScope]
    func scopes(for readers: Readers) async -> [LogScope]
    func basis(of scope: LogScope) async -> Digest?
    func sealingKey(of device: PeerDevice) async -> SealingKey?
    func openingKey(for id: Digest) async -> OpeningKey?
}

package struct LocalDevice: Sendable {
    package let peer: PeerDevice
    package let signingKey: SigningKey

    package init(peer: PeerDevice, signingKey: SigningKey) {
        self.peer = peer
        self.signingKey = signingKey
    }
}
