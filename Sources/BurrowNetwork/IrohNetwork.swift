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
        if let link = await table.live(peer) { return link }
        let attempt = await table.dial(peer) { [self] attempt in try await timed(peer, attempt) }
        do {
            return try await joined(attempt)
        } catch HandshakeError.superseded {
            return try await incoming(from: peer)
        } catch is CancellationError where !Task.isCancelled {
            return try await incoming(from: peer)
        } catch {
            throw .unreachable
        }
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

    private func timed(_ peer: PeerDevice, _ attempt: UUID) async throws -> IrohLink {
        let trace = Trace(.link)
        let start = ContinuousClock.now
        do {
            guard let link = try await within(dialLimit, { [self] in try await dial(peer, attempt) }) else {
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

    private func dial(_ peer: PeerDevice, _ attempt: UUID) async throws -> IrohLink {
        guard let address = await addresses.address(of: peer) else { throw HandshakeError.refused }
        let connection = try await endpoint.connect(to: address.shim)
        guard await table.reached(peer, attempt) else {
            connection.close(code: LinkClose.superseded.rawValue, reason: Data())
            throw CancellationError()
        }
        let outcome = try await Handshake(device: device, directory: directory, connection: connection).dial(expecting: peer)
        let link = IrohLink(peer: outcome.peer, role: .dialer, version: outcome.version, connection: connection)
        await finish(outcome.stream)
        await adopt(link)
        return link
    }

    private func acceptLinks() async {
        while let connection = await endpoint.accept() {
            Task { await answer(connection) }
        }
    }

    private func answer(_ connection: Connection) async {
        let me = device.peer.device
        let table = table
        let handshake = Handshake(device: device, directory: directory, connection: connection)
        guard let outcome = try? await handshake.listen(keeping: { peer in
            let keeps = await table.keepsIncoming(from: peer, me: me)
            if !keeps { Trace(.link).note("incoming \(peer.logCode): refused, this device is dialing it") }
            return keeps
        }) else {
            Trace(.link).note("incoming: handshake did not finish")
            return
        }
        let link = IrohLink(peer: outcome.peer, role: .listener, version: outcome.version, connection: connection)
        await finish(outcome.stream)
        await adopt(link)
    }

    private func finish(_ stream: MessageStream) async {
        await stream.finish()
    }

    private func adopt(_ link: IrohLink) async {
        let table = table
        let since = ContinuousClock.now
        Trace(.link).note("link \(link.peer.logCode): up as \(link.role == .dialer ? "dialer" : "listener")")
        link.start { link in
            Trace(.link).note("link \(link.peer.logCode): down after \(since.millisecondsSince) ms")
            await table.remove(link)
        }
        if let replaced = await table.register(link) {
            replaced.close(.superseded)
        }
        announce.yield(link)
    }
}

actor LinkTable {
    private var links: [PeerDevice: IrohLink] = [:]
    private var dials: [PeerDevice: (id: UUID, task: Task<IrohLink, any Error>, reached: Bool)] = [:]
    private var waiters: [PeerDevice: [UUID: CheckedContinuation<IrohLink?, Never>]] = [:]
    private var closed = false

    func live(_ peer: PeerDevice) -> IrohLink? {
        links[peer].flatMap { $0.isClosed ? nil : $0 }
    }

    func liveLinks() -> [IrohLink] {
        links.values.filter { !$0.isClosed }
    }

    func dial(_ peer: PeerDevice, _ start: @escaping @Sendable (UUID) async throws -> IrohLink) -> Task<IrohLink, any Error> {
        if let running = dials[peer] { return running.task }
        let id = UUID()
        let task = Task { try await start(id) }
        dials[peer] = (id, task, false)
        Task {
            _ = await task.result
            self.dialEnded(peer, id)
        }
        return task
    }

    func reached(_ peer: PeerDevice, _ attempt: UUID) -> Bool {
        guard dials[peer]?.id == attempt else { return false }
        dials[peer]?.reached = true
        return true
    }

    func keepsIncoming(from peer: PeerDevice, me: DeviceID) -> Bool {
        guard let dial = dials.removeValue(forKey: peer) else { return true }
        guard dial.reached else {
            Trace(.link).note("incoming \(peer.logCode): kept, this device's dial had not reached it")
            dial.task.cancel()
            return true
        }
        dials[peer] = dial
        return peer.device < me
    }

    func register(_ link: IrohLink) -> IrohLink? {
        guard !closed else {
            link.close(.done)
            return nil
        }
        let replaced = links.updateValue(link, forKey: link.peer)
        for waiter in (waiters.removeValue(forKey: link.peer) ?? [:]).values { waiter.resume(returning: link) }
        return replaced === link ? nil : replaced
    }

    func remove(_ link: IrohLink) {
        if links[link.peer] === link { links[link.peer] = nil }
    }

    func awaitLink(_ peer: PeerDevice, for duration: Duration) async -> IrohLink? {
        if let link = live(peer) { return link }
        let id = UUID()
        Task {
            try? await Task.sleep(for: duration)
            self.timeOut(peer, id)
        }
        return await withCheckedContinuation { continuation in
            waiters[peer, default: [:]][id] = continuation
        }
    }

    func closeAll() -> [IrohLink] {
        closed = true
        defer { links = [:] }
        return Array(links.values)
    }

    private func timeOut(_ peer: PeerDevice, _ id: UUID) {
        waiters[peer]?.removeValue(forKey: id)?.resume(returning: nil)
    }

    private func dialEnded(_ peer: PeerDevice, _ attempt: UUID) {
        if dials[peer]?.id == attempt { dials[peer] = nil }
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
