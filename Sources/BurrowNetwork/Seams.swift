import BurrowCore
import BurrowShim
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

    package var isDialable: Bool { !relays.isEmpty || !direct.isEmpty }
}

package protocol DeviceDirectory: Sendable {
    func credential() async -> Data
    func admits(_ peer: PeerDevice, signer: VerifyingKey, credential: Data) async -> Bool
}

package protocol AddressSource: Sendable {
    var address: DeviceAddress { get }
    var localPort: UInt16? { get }
    func addressChanged(from known: DeviceAddress, within limit: Duration) async -> DeviceAddress
}

extension AddressSource {
    package func reachable(within limit: Duration = .seconds(15)) async -> DeviceAddress {
        let deadline = ContinuousClock.now + limit
        var address = address
        while address.relays.isEmpty, ContinuousClock.now < deadline {
            let next = await addressChanged(from: address, within: deadline - .now)
            guard next != address else { break }
            address = next
        }
        return address
    }
}

package protocol AddressBook: Sendable {
    func addresses(of peer: PeerDevice) -> AsyncStream<DeviceAddress>
}

package struct RelayServer: Hashable, Sendable {
    package let url: URL
    package let token: String?

    package static var defaults: [URL] { defaultRelays().compactMap(URL.init(string:)) }

    package init(url: URL, token: String? = nil) {
        self.url = url
        self.token = token
    }
}

package struct EndpointSettings: Hashable, Sendable {
    package var relays: [RelayServer]
    package var proxy: URL?
    package var direct: Bool
    package var dialLimit: Duration

    package init(relays: [RelayServer], proxy: URL? = nil, direct: Bool = true, dialLimit: Duration = LinkProtocol.dialLimit) {
        self.relays = relays
        self.proxy = proxy
        self.direct = direct
        self.dialLimit = dialLimit
    }
    func dialable(_ address: DeviceAddress) -> DeviceAddress? {
        guard !direct, proxy == nil else { return address }
        let known = Set((relays.map(\.url) + RelayServer.defaults).map(\.serverAddress))
        let relays = address.relays.filter { URL(string: $0).map { known.contains($0.serverAddress) } ?? false }
        return relays.isEmpty ? nil : DeviceAddress(endpoint: address.endpoint, relays: relays, direct: [])
    }
}
