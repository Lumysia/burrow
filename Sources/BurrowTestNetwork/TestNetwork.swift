import BurrowCore
import BurrowNetwork
import BurrowShim
import Foundation

package enum TestNetworkError: Error, Equatable {
    case relayFailed
    case deviceFailed
    case noAddress
    case boardFailed
    case proxyFailed
    case mailFailed
}

package final class TestNetwork: Sendable {
    package let relayURL: URL
    private let relays: [LocalRelay]
    private let registry = Registry()

    private init(relays: [LocalRelay], relayURL: URL) {
        self.relays = relays
        self.relayURL = relayURL
    }

    package static func start(farRelay latency: Duration? = nil) async throws(TestNetworkError) -> TestNetwork {
        guard let relay = try? await LocalRelay.start(latencyMs: 0), let url = URL(string: relay.url()) else { throw .relayFailed }
        guard let latency else { return TestNetwork(relays: [relay], relayURL: url) }
        guard let far = try? await LocalRelay.start(latencyMs: UInt64(latency / .milliseconds(1))) else { throw .relayFailed }
        return TestNetwork(relays: [far, relay], relayURL: url)
    }

    package func device(of person: PersonID = .random(), direct: Bool = true, proxy: URL? = nil) async throws(TestNetworkError) -> TestDevice {
        let local = LocalDevice(peer: PeerDevice(person: person, device: .random()), signer: .generate())
        await registry.enroll(local.peer, signer: local.signer.verifyingKey)
        return try await start(local, direct: direct, proxy: proxy)
    }

    package func device(_ local: LocalDevice, directory: any DeviceDirectory, addresses: (any AddressBook)? = nil) async throws(TestNetworkError) -> TestDevice {
        try await start(local, direct: true, directory: directory, addresses: addresses)
    }

    package func impostor(claiming peer: PeerDevice) async throws(TestNetworkError) -> TestDevice {
        try await start(LocalDevice(peer: peer, signer: .generate()), direct: true)
    }

    package func restart(_ device: TestDevice, direct: Bool = true) async throws(TestNetworkError) -> TestDevice {
        await device.network.close()
        return try await start(device.local, direct: direct)
    }

    package func forget(_ peer: PeerDevice) async {
        await registry.forget(peer)
    }

    package func publish(_ peer: PeerDevice, at address: DeviceAddress) async {
        await registry.publish(peer, address)
    }

    package func address(of peer: PeerDevice) async -> DeviceAddress? {
        await registry.address(of: peer)
    }

    package func stop() async {
        for relay in relays { await relay.stop() }
    }

    private func start(_ local: LocalDevice, direct: Bool, proxy: URL? = nil, directory: (any DeviceDirectory)? = nil, addresses: (any AddressBook)? = nil) async throws(TestNetworkError) -> TestDevice {
        let settings = EndpointSettings(relays: relays.compactMap { URL(string: $0.url()).map { RelayServer(url: $0) } }, proxy: proxy, direct: direct)
        let network: IrohNetwork
        do {
            network = try await IrohNetwork.start(device: local, directory: directory ?? TestDirectory(registry: registry), addresses: addresses ?? TestAddressBook(registry: registry), settings: settings)
        } catch {
            throw .deviceFailed
        }
        let device = TestDevice(local: local, network: network)
        try await publish(device)
        return device
    }

    private func publish(_ device: TestDevice) async throws(TestNetworkError) {
        let registry = registry
        let network = device.network
        let address = await network.reachable(within: .seconds(10))
        guard !address.relays.isEmpty else {
            await network.close()
            throw .noAddress
        }
        await registry.publish(device.peer, address)
        Task {
            var known = address
            while !network.isClosed {
                let next = await network.addressChanged(from: known, within: .seconds(60))
                if next != known {
                    await registry.publish(device.peer, next)
                    known = next
                }
            }
        }
    }
}

package struct TestDevice: Sendable {
    package let local: LocalDevice
    package let network: IrohNetwork

    package var peer: PeerDevice { local.peer }
}

actor Registry {
    private var signers: [PeerDevice: VerifyingKey] = [:]
    private var addresses: [PeerDevice: DeviceAddress] = [:]

    func enroll(_ peer: PeerDevice, signer: VerifyingKey) {
        signers[peer] = signer
    }

    func forget(_ peer: PeerDevice) {
        signers[peer] = nil
    }

    func signer(of peer: PeerDevice) -> VerifyingKey? {
        signers[peer]
    }

    func publish(_ peer: PeerDevice, _ address: DeviceAddress) {
        addresses[peer] = address
    }

    func address(of peer: PeerDevice) -> DeviceAddress? {
        addresses[peer]
    }
}

struct TestDirectory: DeviceDirectory {
    let registry: Registry

    func credential() async -> Data { Data() }

    func admits(_ peer: PeerDevice, signer: VerifyingKey, credential: Data) async -> Bool {
        await registry.signer(of: peer) == signer
    }
}

struct TestAddressBook: AddressBook {
    let registry: Registry

    func address(of peer: PeerDevice) async -> DeviceAddress? {
        await registry.address(of: peer)
    }
}

package final class TestProxy: Sendable {
    package let url: URL
    private let proxy: LocalProxy

    private init(proxy: LocalProxy, url: URL) {
        self.proxy = proxy
        self.url = url
    }

    package static func start(_ kind: ProxyKind = .socks5, latency: Duration = .zero) async throws(TestNetworkError) -> TestProxy {
        guard let proxy = try? await LocalProxy.start(kind: kind, latencyMs: UInt64(latency / .milliseconds(1))), let url = URL(string: proxy.url()) else { throw .proxyFailed }
        return TestProxy(proxy: proxy, url: url)
    }

    package var tunnels: UInt32 { proxy.tunnels() }

    package func stop() {
        proxy.stop()
    }
}
