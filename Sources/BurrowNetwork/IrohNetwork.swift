import BurrowCore
import BurrowShim
import Foundation
import Synchronization

package final class IrohNetwork: Network, AddressSource {
    package let links: AsyncStream<any Link>
    package let device: LocalDevice
    private let announce: AsyncStream<any Link>.Continuation
    private let state: Mutex<State>
    private let directory: any DeviceDirectory
    private let addresses: any AddressBook
    private let table = LinkTable()
    private let closed = Mutex(false)
    private let alongside = Mutex<[@Sendable () async -> Void]>([])

    private struct State {
        var ground: Ground
        var settings: EndpointSettings
        var renewal: Task<Void, Never>?
        var lastAwake = ContinuousClock.now
    }

    static let keepAlive: Duration = .seconds(5)
    static let idleTimeout: Duration = .seconds(30)
    static let answersAtOnce = 64
    static let datagramQueue: UInt64 = 64 << 10

    private init(device: LocalDevice, ground: Ground, directory: any DeviceDirectory, addresses: any AddressBook, settings: EndpointSettings) {
        self.device = device
        state = Mutex(State(ground: ground, settings: settings))
        self.directory = directory
        self.addresses = addresses
        (links, announce) = AsyncStream.makeStream()
    }

    package static func start(
        device: LocalDevice,
        directory: any DeviceDirectory,
        addresses: any AddressBook,
        settings: EndpointSettings
    ) async throws(ChannelError) -> IrohNetwork {
        let ground = try await Ground.bound(for: device, settings)
        let network = IrohNetwork(device: device, ground: ground, directory: directory, addresses: addresses, settings: settings)
        Task { await network.acceptLinks(at: ground.endpoint) }
        return network
    }

    package var address: DeviceAddress { DeviceAddress(endpoint.address()) }

    package var localPort: UInt16? { endpoint.localPort() }

    package func addressChanged(from known: DeviceAddress, within limit: Duration) async -> DeviceAddress {
        let deadline = ContinuousClock.now + limit
        while true {
            let endpoint = await current()
            let next = DeviceAddress(await endpoint.addressChanged(known: known.shim, withinMs: UInt64(max(deadline - .now, .zero) / .milliseconds(1))))
            guard next == known, !isClosed, !isCurrent(endpoint) else { return next }
        }
    }

    @discardableResult
    package func renewAfterSleep(now: ContinuousClock.Instant = .now) async -> Bool {
        let (slept, renewal) = state.withLock { state in
            let slept = now - state.lastAwake
            state.lastAwake = now
            return (slept, slept > Self.idleTimeout ? startRenewal(&state) : state.renewal)
        }
        let isLong = slept > Self.idleTimeout
        if isLong { Trace(.link).note("asleep for \(slept.components.seconds) s: starting the network again") }
        await renewal?.value
        return isLong
    }

    package var isRelayOnly: Bool { !settings.direct }

    package func set(relayOnly: Bool) async {
        let isChanged = state.withLock { state in
            defer { state.settings.direct = !relayOnly }
            return state.settings.direct == relayOnly
        }
        guard isChanged else { return }
        await state.withLock { $0.renewal }?.value
        await renew()
    }

    func homeRelays() -> [(address: String, isConnected: Bool)] {
        endpoint.homeRelays().compactMap { home in URL(string: home.url).map { ($0.serverAddress, home.isConnected) } }
    }

    private var settings: EndpointSettings { state.withLock { $0.settings } }

    package func whenRenewing(_ action: @escaping @Sendable () async -> Void) {
        alongside.withLock { $0.append(action) }
    }

    package func renew() async {
        await state.withLock { startRenewal(&$0) }?.value
    }

    private func startRenewal(_ state: inout State) -> Task<Void, Never>? {
        if let running = state.renewal { return running }
        guard !isClosed else { return nil }
        let next = Task { [old = state.ground] in await self.replace(old) }
        state.renewal = next
        return next
    }

    private func replace(_ old: Ground) async {
        let start = ContinuousClock.now
        for link in await table.startOver() { link.close(.done) }
        await old.leave()
        let left = start.millisecondsSince
        for action in alongside.withLock({ $0 }) { await action() }
        var next: Ground?
        while next == nil, !isClosed {
            next = try? await Ground.bound(for: device, settings)
            if next == nil { try? await Task.sleep(for: .seconds(1)) }
        }
        state.withLock { state in
            if let next { state.ground = next }
            state.renewal = nil
        }
        guard let next, !isClosed else { return }
        Task { await self.acceptLinks(at: next.endpoint) }
        Trace(.link).note("network started again: the old one closed in \(left) ms, the new one up after \(start.millisecondsSince) ms")
    }

    var endpoint: Endpoint { state.withLock { $0.ground.endpoint } }

    private func current() async -> Endpoint {
        while let renewal = state.withLock({ $0.renewal }) { await renewal.value }
        return endpoint
    }

    private func isCurrent(_ endpoint: Endpoint) -> Bool {
        state.withLock { $0.renewal == nil && $0.ground.endpoint === endpoint }
    }

    package func linkedPaths() async -> [PeerDevice: [NetworkPath]] {
        await table.liveLinks().reduce(into: [:]) { $0[$1.peer] = $1.paths }
    }

    package func link(to peer: PeerDevice) async throws(ChannelError) -> any Link {
        while true {
            let endpoint = await current()
            switch await table.way(to: peer, dialing: { [self] in try await timed(peer, $0, again: $1) }) {
            case .link(let link): return link
            case .dial(let attempt):
                do { return try await dialed(peer, attempt, from: endpoint) } catch { if isCurrent(endpoint) || Task.isCancelled || isClosed { throw error } }
            case .arriving:
                if let link = await table.awaitLink(peer, for: LinkProtocol.handshakeDeadline) { return link }
                if Task.isCancelled { throw .unreachable }
            }
        }
    }

    private func dialed(_ peer: PeerDevice, _ attempt: Task<IrohLink, any Error>, from endpoint: Endpoint) async throws(ChannelError) -> any Link {
        do {
            return try await joined(attempt)
        } catch {
            guard attempt.isCancelled || (error as? HandshakeError)?.gaveWay == true, isCurrent(endpoint), !Task.isCancelled else { throw .unreachable }
            return try await incoming(from: peer)
        }
    }

    package func leaveLostLinks() async {
        for link in await table.liveLinks() where !link.isCarriedNearby {
            Trace(.link).note("link \(link.peer.logCode): left, this device lost its networks")
            await link.close()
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
        await state.withLock { $0.renewal }?.value
        await state.withLock { $0.ground }.leave()
        for link in await table.closeAll() { await link.close() }
        announce.finish()
    }

    private func timed(_ peer: PeerDevice, _ attempt: UUID, again: AsyncStream<Void>) async throws -> IrohLink {
        let trace = Trace(.link)
        let start = ContinuousClock.now
        do {
            guard let link = try await within(settings.dialLimit, { [self] in try await dial(peer, attempt, again: again) }) else {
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
        let link = try await PeerDial(peer: peer, attempt: attempt, again: again, device: device, endpoint: await current(), directory: directory, addresses: addresses, table: table, settings: settings).link()
        start(link)
        return link
    }

    private func acceptLinks(at endpoint: Endpoint) async {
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
            let keeps = await table.keepsIncoming(arrival, from: peer, at: connection.remoteId(), since: since, me: me)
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

private struct Ground: Sendable {
    let endpoint: Endpoint
    let bridge: ProxyBridge?

    static func bound(for device: LocalDevice, _ settings: EndpointSettings) async throws(ChannelError) -> Ground {
        let bridge = try await ProxyBridge.started(for: settings.proxy)
        let config = EndpointConfig(
            secretKey: device.signer.suite.derive(.endpointKey, from: device.signer.seed),
            alpn: LinkProtocol.alpn,
            relays: settings.relays.map { Relay(url: $0.url.absoluteString, token: $0.token) },
            proxy: bridge,
            direct: settings.direct,
            keepAliveMs: UInt64(IrohNetwork.keepAlive / .milliseconds(1)),
            idleTimeoutMs: UInt64(IrohNetwork.idleTimeout / .milliseconds(1)),
            congestion: .bbr3,
            datagramQueue: IrohNetwork.datagramQueue
        )
        do {
            return Ground(endpoint: try await Endpoint.bind(config: config), bridge: bridge)
        } catch {
            bridge?.stop()
            throw .unreachable
        }
    }

    func leave() async {
        await endpoint.close()
        bridge?.stop()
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
        ClosedPeer.isAnError()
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
