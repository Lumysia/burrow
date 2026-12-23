import BurrowCore
import BurrowShim
import Foundation
import Synchronization

package final class IrohNetwork: Network, AddressSource {
    package let links: AsyncStream<any Link>
    package let device: LocalDevice
    private let announce: AsyncStream<any Link>.Continuation
    private let endpoint: Endpoint
    private let directory: any DeviceDirectory
    private let addresses: any AddressBook
    private let table = LinkTable()
    private let bridge: ProxyBridge?
    private let dialLimit: Duration
    private let closed = Mutex(false)

    static let keepAlive: Duration = .seconds(5)
    static let idleTimeout: Duration = .seconds(30)
    static let answersAtOnce = 64

    private init(device: LocalDevice, endpoint: Endpoint, bridge: ProxyBridge?, directory: any DeviceDirectory, addresses: any AddressBook, dialLimit: Duration) {
        self.device = device
        self.endpoint = endpoint
        self.bridge = bridge
        self.directory = directory
        self.addresses = addresses
        self.dialLimit = dialLimit
        (links, announce) = AsyncStream.makeStream()
    }

    package static func start(
        device: LocalDevice,
        directory: any DeviceDirectory,
        addresses: any AddressBook,
        settings: EndpointSettings
    ) async throws(ChannelError) -> IrohNetwork {
        let bridge = try await ProxyBridge.started(for: settings.proxy)
        let config = EndpointConfig(
            secretKey: device.signer.suite.derive(.endpointKey, from: device.signer.seed),
            alpn: LinkProtocol.alpn,
            relays: settings.relays.map { Relay(url: $0.url.absoluteString, token: $0.token) },
            proxy: bridge,
            direct: settings.direct,
            keepAliveMs: UInt64(keepAlive / .milliseconds(1)),
            idleTimeoutMs: UInt64(idleTimeout / .milliseconds(1))
        )
        let endpoint: Endpoint
        do {
            endpoint = try await Endpoint.bind(config: config)
        } catch {
            throw .unreachable
        }
        let network = IrohNetwork(device: device, endpoint: endpoint, bridge: bridge, directory: directory, addresses: addresses, dialLimit: settings.dialLimit)
        Task { await network.acceptLinks() }
        return network
    }

    package var address: DeviceAddress { DeviceAddress(endpoint.address()) }

    package func addressChanged(from known: DeviceAddress, within limit: Duration) async -> DeviceAddress {
        DeviceAddress(await endpoint.addressChanged(known: known.shim, withinMs: UInt64(limit / .milliseconds(1))))
    }

    package func linkedPaths() async -> [PeerDevice: [NetworkPath]] {
        await table.liveLinks().reduce(into: [:]) { $0[$1.peer] = $1.paths }
    }

    package func link(to peer: PeerDevice) async throws(ChannelError) -> any Link {
        while true {
            switch await table.way(to: peer, dialing: { [self] in try await timed(peer, $0, again: $1) }) {
            case .link(let link): return link
            case .dial(let attempt): return try await dialed(peer, attempt)
            case .arriving:
                if let link = await table.awaitLink(peer, for: LinkProtocol.handshakeDeadline) { return link }
                if Task.isCancelled { throw .unreachable }
            }
        }
    }

    private func dialed(_ peer: PeerDevice, _ attempt: Task<IrohLink, any Error>) async throws(ChannelError) -> any Link {
        do {
            return try await joined(attempt)
        } catch {
            let gaveWay = attempt.isCancelled || error as? HandshakeError == .superseded
            guard gaveWay, !Task.isCancelled else { throw .unreachable }
            return try await incoming(from: peer)
        }
    }

    package func dialAgain(_ peer: PeerDevice? = nil) async {
        await table.dialAgain(peer)
    }

    private func incoming(from peer: PeerDevice) async throws(ChannelError) -> any Link {
        guard let link = await table.awaitLink(peer, for: LinkProtocol.handshakeDeadline) else { throw .unreachable }
        return link
    }

    package var isClosed: Bool { closed.withLock { $0 } }

    package func close() async {
        closed.withLock { $0 = true }
        await endpoint.close()
        for link in await table.closeAll() { await link.close() }
        bridge?.stop()
        announce.finish()
    }

    private func timed(_ peer: PeerDevice, _ attempt: UUID, again: AsyncStream<Void>) async throws -> IrohLink {
        let trace = Trace(.link)
        let start = ContinuousClock.now
        do {
            guard let link = try await within(dialLimit, { [self] in try await dial(peer, attempt, again: again) }) else {
                trace.problem("dial \(peer.logCode): no answer in \(start.millisecondsSince) ms")
                throw HandshakeError.timedOut
            }
            trace.note("dial \(peer.logCode): linked in \(start.millisecondsSince) ms")
            return link
        } catch {
            if !(error is CancellationError), (error as? HandshakeError) != .timedOut {
                trace.note("dial \(peer.logCode): failed in \(start.millisecondsSince) ms")
            }
            throw error
        }
    }

    private func dial(_ peer: PeerDevice, _ attempt: UUID, again: AsyncStream<Void>) async throws -> IrohLink {
        let connection = try await connect(to: peer, again: again)
        guard await table.reached(peer, attempt) else {
            connection.close(code: LinkClose.superseded.rawValue, reason: Data())
            throw CancellationError()
        }
        let outcome = try await Handshake(device: device, directory: directory, connection: connection).dial(expecting: peer)
        let link = IrohLink(peer: outcome.peer, role: .dialer, version: outcome.version, connection: connection)
        await outcome.stream.finish()
        guard await table.registerDialed(link, attempt) else { throw CancellationError() }
        start(link)
        return link
    }

    private enum DialStep: Sendable {
        case lookUp
        case address(DeviceAddress)
        case lookedUp
        case connected(Connection)
        case failed(any Error)
    }

    private func connect(to peer: PeerDevice, again: AsyncStream<Void>) async throws -> Connection {
        let (steps, deliver) = AsyncStream<DialStep>.makeStream()
        deliver.yield(.lookUp)
        let asking = Task {
            for await _ in again {
                Trace(.link).note("dial \(peer.logCode): trying again beside the first try")
                deliver.yield(.lookUp)
            }
        }
        defer {
            asking.cancel()
            deliver.finish()
        }
        var running = 0
        var failure: any Error = HandshakeError.refused
        for await step in steps {
            switch step {
            case .lookUp:
                running += 1
                let found = addresses.addresses(of: peer)
                Task {
                    for await address in found { deliver.yield(.address(address)) }
                    deliver.yield(.lookedUp)
                }
            case .address(let address):
                running += 1
                Task { [endpoint] in
                    do {
                        let connection = try await endpoint.connect(to: address.shim)
                        if case .terminated = deliver.yield(.connected(connection)) { connection.close(code: LinkClose.superseded.rawValue, reason: Data()) }
                    } catch {
                        deliver.yield(.failed(error))
                    }
                }
            case .connected(let connection): return connection
            case .lookedUp: running -= 1
            case .failed(let error):
                running -= 1
                failure = error
            }
            if running == 0 { throw failure }
        }
        throw CancellationError()
    }

    private func acceptLinks() async {
        await withTaskGroup(of: Void.self) { group in
            var answering = 0
            while let connection = await endpoint.accept() {
                if answering == Self.answersAtOnce { await group.next() } else { answering += 1 }
                group.addTask { await self.answer(connection) }
            }
        }
    }

    private func answer(_ connection: Connection) async {
        let me = device.peer.device
        let table = table
        let arrival = UUID()
        let since = ContinuousClock.now
        let kept = Mutex<PeerDevice?>(nil)
        let handshake = Handshake(device: device, directory: directory, connection: connection)
        let outcome = try? await handshake.listen(keeping: { peer in
            let keeps = await table.keepsIncoming(arrival, from: peer, since: since, me: me)
            if keeps { kept.withLock { $0 = peer } } else { Trace(.link).note("incoming \(peer.logCode): refused, this device's own dial wins") }
            return keeps
        })
        if let outcome {
            let link = IrohLink(peer: outcome.peer, role: .listener, version: outcome.version, connection: connection)
            await outcome.stream.finish()
            await table.register(link)
            start(link)
        } else {
            Trace(.link).note("incoming: handshake did not finish")
        }
        if let peer = kept.withLock({ $0 }) { await table.arrivalEnded(arrival, from: peer) }
    }

    private func start(_ link: IrohLink) {
        let table = table
        let since = ContinuousClock.now
        Trace(.link).note("link \(link.peer.logCode): up as \(link.role == .dialer ? "dialer" : "listener")")
        link.start { link in
            Trace(.link).note("link \(link.peer.logCode): down after \(since.millisecondsSince) ms")
            await table.remove(link)
        }
        announce.yield(link)
    }
}

extension DeviceAddress {
    init(_ address: EndpointAddress) {
        self.init(endpoint: address.id, relays: address.relays, direct: address.direct)
    }

    var shim: EndpointAddress {
        EndpointAddress(id: endpoint, relays: relays, direct: direct)
    }
}

extension ProxyBridge {
    static func started(for proxy: URL?) async throws(ChannelError) -> ProxyBridge? {
        guard let proxy else { return nil }
        do {
            return try await ProxyBridge.start(upstream: proxy.absoluteString)
        } catch {
            throw .unreachable
        }
    }
}

private func joined<Success: Sendable>(_ attempt: Task<Success, any Error>) async throws -> Success {
    let (outcomes, deliver) = AsyncStream<Result<Success, any Error>>.makeStream()
    Task {
        deliver.yield(await attempt.result)
        deliver.finish()
    }
    for await outcome in outcomes { return try outcome.get() }
    throw CancellationError()
}
