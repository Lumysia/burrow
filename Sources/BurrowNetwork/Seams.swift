import BurrowCore
import Foundation

package struct DeviceAddress: Hashable, Sendable, Codable {
    package let endpoint: Data
    package let relays: [String]
    package let direct: [String]

    package init(endpoint: Data, relays: [String], direct: [String]) {
        self.endpoint = endpoint
        self.relays = relays
        self.direct = direct
    }
}

package struct LocalDevice: Sendable {
    package let peer: PeerDevice
    package let signer: SigningKey

    package init(peer: PeerDevice, signer: SigningKey) {
        self.peer = peer
        self.signer = signer
    }
}

package protocol DeviceDirectory: Sendable {
    func credential() async -> Data
    func admits(_ peer: PeerDevice, signer: VerifyingKey, credential: Data) async -> Bool
}

package protocol AddressBook: Sendable {
    func address(of peer: PeerDevice) async -> DeviceAddress?
}

package struct RelayServer: Hashable, Sendable {
    package let url: URL
    package let token: String?

    package init(url: URL, token: String? = nil) {
        self.url = url
        self.token = token
    }
}

package struct EndpointSettings: Hashable, Sendable {
    package var relays: [RelayServer]
    package var proxy: URL?
    package var direct: Bool

    package init(relays: [RelayServer], proxy: URL? = nil, direct: Bool = true) {
        self.relays = relays
        self.proxy = proxy
        self.direct = direct
    }
}
