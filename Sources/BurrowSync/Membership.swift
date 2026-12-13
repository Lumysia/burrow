import BurrowCore
import Foundation

package struct ScopeDevice: Hashable, Sendable {
    package let peer: PeerDevice
    package let verifyingKey: VerifyingKey
    package let lastSequence: UInt64?

    package init(peer: PeerDevice, verifyingKey: VerifyingKey, lastSequence: UInt64? = nil) {
        self.peer = peer
        self.verifyingKey = verifyingKey
        self.lastSequence = lastSequence
    }

    package var isActive: Bool { lastSequence == nil }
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
