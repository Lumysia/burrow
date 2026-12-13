import Foundation

package struct LocalDevice: Sendable {
    package let peer: PeerDevice
    package let signer: SigningKey

    package init(peer: PeerDevice, signer: SigningKey) {
        self.peer = peer
        self.signer = signer
    }
}
