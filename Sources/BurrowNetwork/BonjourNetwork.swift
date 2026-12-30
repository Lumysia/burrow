#if canImport(Network)
import BurrowCore
import Foundation
import Network

package actor BonjourNetwork: LocalNetwork {
    package static let serviceType = "_burrow._udp"
    static let chunkBytes = 200
    static let arrivalsAtOnce = 64
    static let settling: Duration = .seconds(2)

    private struct Sighting {
        let endpoint: NWEndpoint
        let entry: LocalEntry
    }

    private struct Advert {
        let listener: NWListener
        var entry: LocalEntry
    }

    private let queue = DispatchSerialQueue(label: "burrow.bonjour")
    private var monitors: [NWInterface.InterfaceType: NWPathMonitor] = [:]
    private var joined: [NWInterface.InterfaceType: Bool] = [:]
    private var settle: Task<Void, Never>?
    private var looksPeerToPeer: Bool?
    private var anyNetwork: NWPathMonitor?
    private var cutOff: Task<Void, Never>?
    private var cutOffWatchers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var announced: [LocalEntry] = []
    private var isAllowed = true
    private var browsing: NetworkReport.LocalAccess = .unknown
    private var port: UInt16?
    private var adverts: [String: Advert] = [:]
    private var retiring: [String: NWListener] = [:]
    private var browser: NWBrowser?
    private var sighted: [String: Sighting] = [:]
    private var seenOver: [String] = []
    private var watchers: [UUID: AsyncStream<[LocalEntry]>.Continuation] = [:]
    private var routes: [String: LoopbackRoute] = [:]
    private var arrivals: [ObjectIdentifier: Splice] = [:]

    package nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let followsNetworks: Bool

    package init() {
        self.init(followsNetworks: true)
    }

    init(followsNetworks: Bool) {
        self.followsNetworks = followsNetworks
    }

    package func announce(_ entries: [LocalEntry], answeringAt port: UInt16?) {
        announced = entries
        self.port = port
        advertise()
    }

    package func sightings() -> AsyncStream<[LocalEntry]> {
        let (stream, continuation) = AsyncStream<[LocalEntry]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        watchers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.forgetWatcher(id) } }
        continuation.yield(sighted.values.map(\.entry))
        watchNetworks()
        return stream
    }

    package func route(to name: String) async -> String? {
        guard isAllowed, looksPeerToPeer == true, let sighting = sighted[name] else { return nil }
        if let route = routes[name] { return await route.address() }
        guard let route = LoopbackRoute(to: sighting.endpoint, onFailure: { [weak self] route in
            Task { await self?.routeFailed(name, route) }
        }) else { return nil }
        routes[name] = route
        return await route.address()
    }

    private func routeFailed(_ name: String, _ route: LoopbackRoute) {
        guard routes[name] === route else { return }
        routes[name] = nil
        route.stop()
        tellWatchers()
    }

    package func cutOffs() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        cutOffWatchers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.forgetCutOffWatcher(id) } }
        watchNetworks()
        return stream
    }

    package func allow(_ isAllowed: Bool) {
        guard isAllowed != self.isAllowed else { return }
        self.isAllowed = isAllowed
        if !isAllowed { leaveNeighbours() }
        advertise()
        browse()
        tellWatchers()
    }

    package func access() -> NetworkReport.LocalAccess { isAllowed ? browsing : .off }

    private func leaveNeighbours() {
        sighted = [:]
        for route in routes.values { route.stop() }
        routes = [:]
        for splice in arrivals.values { splice.end() }
        arrivals = [:]
    }

    package func stop() {
        settle?.cancel()
        cutOff?.cancel()
        anyNetwork?.cancel()
        anyNetwork = nil
        for monitor in monitors.values { monitor.cancel() }
        monitors = [:]
        joined = [:]
        looksPeerToPeer = nil
        announced = []
        advertise()
        browser?.cancel()
        browser = nil
        leaveNeighbours()
        for watcher in watchers.values { watcher.finish() }
        watchers = [:]
        for watcher in cutOffWatchers.values { watcher.finish() }
        cutOffWatchers = [:]
    }

    private func forgetWatcher(_ id: UUID) {
        watchers[id] = nil
    }

    private func forgetCutOffWatcher(_ id: UUID) {
        cutOffWatchers[id] = nil
    }

    private func watchNetworks() {
        guard followsNetworks, monitors.isEmpty else { return }
        for type in [NWInterface.InterfaceType.wifi, .wiredEthernet] {
            let monitor = NWPathMonitor(requiredInterfaceType: type)
            monitor.pathUpdateHandler = { [weak self] path in
                let isUp = path.status == .satisfied
                self?.assumeIsolated { $0.network(type, isUp: isUp) }
            }
            monitors[type] = monitor
            monitor.start(queue: queue)
        }
        let anyNetwork = NWPathMonitor()
        anyNetwork.pathUpdateHandler = { [weak self] path in
            let isUp = path.status == .satisfied
            self?.assumeIsolated { $0.anyNetwork(isUp: isUp) }
        }
        self.anyNetwork = anyNetwork
        anyNetwork.start(queue: queue)
    }

    private func anyNetwork(isUp: Bool) {
        cutOff?.cancel()
        guard !isUp else { return }
        cutOff = Task {
            try? await Task.sleep(for: Self.settling)
            guard !Task.isCancelled else { return }
            for watcher in cutOffWatchers.values { watcher.yield() }
        }
    }

    private func network(_ type: NWInterface.InterfaceType, isUp: Bool) {
        joined[type] = isUp
        guard !monitors.isEmpty, joined.count == monitors.count else { return }
        let wanted = !joined.values.contains(true)
        settle?.cancel()
        guard looksPeerToPeer != nil else { return look(peerToPeer: wanted) }
        settle = Task {
            try? await Task.sleep(for: Self.settling)
            if !Task.isCancelled { look(peerToPeer: wanted) }
        }
    }

    func look(peerToPeer wanted: Bool) {
        guard wanted != looksPeerToPeer else { return }
        Trace(.link).note("nearby: \(wanted ? "on no network, also looking device to device, its radio \(Self.radio)" : "on a network, looking there")")
        looksPeerToPeer = wanted
        browse()
        tellWatchers()
    }

    private static func parameters(peerToPeer: Bool) -> NWParameters {
        let parameters = NWParameters.udp
        parameters.includePeerToPeer = peerToPeer
        return parameters
    }

    private func advertise() {
        let announced = isAllowed ? announced : []
        let names = Set(announced.map(\.name))
        adverts.keys.filter { !names.contains($0) }.forEach(retire)
        for entry in announced where retiring[entry.name] == nil {
            if let advert = adverts[entry.name] {
                guard advert.entry != entry else { continue }
                adverts[entry.name]?.entry = entry
                advert.listener.service = Self.service(entry)
            } else if let listener = try? NWListener(using: Self.parameters(peerToPeer: true)) {
                adverts[entry.name] = Advert(listener: listener, entry: entry)
                listener.service = Self.service(entry)
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { return connection.cancel() }
                    assumeIsolated { $0.arrived(connection) }
                }
                listener.stateUpdateHandler = { [weak self] state in
                    guard case .failed(let error) = state else { return }
                    self?.assumeIsolated { $0.advertFailed(entry.name, error) }
                }
                listener.start(queue: queue)
            }
        }
    }

    private func retire(_ name: String) {
        guard let listener = adverts.removeValue(forKey: name)?.listener else { return }
        retiring[name] = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard case .cancelled = state else { return }
            self?.assumeIsolated { $0.retired(name) }
        }
        listener.cancel()
    }

    private func retired(_ name: String) {
        retiring[name] = nil
        advertise()
    }

    private func advertFailed(_ name: String, _ error: NWError) {
        Trace(.link).problem("nearby: announcing failed, \(error)")
        again { $0.retire(name) }
    }

    private func browse() {
        browser?.cancel()
        browser = nil
        browsing = .unknown
        guard isAllowed, let looksPeerToPeer else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: Self.parameters(peerToPeer: looksPeerToPeer))
        self.browser = browser
        let id = ObjectIdentifier(browser)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.assumeIsolated { if $0.isBrowsing(with: id) { $0.saw(results) } }
        }
        browser.stateUpdateHandler = { [weak self] state in
            self?.assumeIsolated { if $0.isBrowsing(with: id) { $0.browserBecame(state, id) } }
        }
        browser.start(queue: queue)
    }

    private func browserBecame(_ state: NWBrowser.State, _ id: ObjectIdentifier) {
        switch state {
        case .ready:
            browsing = .allowed
        case .waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))):
            browsing = .denied
        case .failed(let error):
            Trace(.link).problem("nearby: looking failed, \(error)")
            again { if $0.isBrowsing(with: id) { $0.browse() } }
        default:
            break
        }
    }

    private func isBrowsing(with id: ObjectIdentifier) -> Bool {
        browser.map(ObjectIdentifier.init) == id
    }

    private func again(_ step: @escaping @Sendable (isolated BonjourNetwork) -> Void) {
        Task {
            try? await Task.sleep(for: Self.settling)
            step(self)
        }
    }

    private static var radio: String {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return "unknown" }
        defer { freeifaddrs(list) }
        let radio = sequence(first: list, next: \.pointee.ifa_next).first { String(cString: $0.pointee.ifa_name) == "awdl0" }
        guard let flags = radio?.pointee.ifa_flags else { return "missing" }
        return "\(flags & UInt32(IFF_UP) != 0 ? "up" : "down"), \(flags & UInt32(IFF_RUNNING) != 0 ? "running" : "idle")"
    }

    private func noteSeen(_ results: Set<NWBrowser.Result>) {
        let ways = Set(results.flatMap { $0.interfaces.map(\.name) }).sorted()
        guard ways != seenOver else { return }
        seenOver = ways
        Trace(.link).note("nearby: \(results.count) announced, over \(ways.isEmpty ? "nothing" : ways.joined(separator: " "))")
    }

    private func saw(_ results: Set<NWBrowser.Result>) {
        noteSeen(results)
        sighted = results.reduce(into: [:]) { seen, result in
            guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let record) = result.metadata, let value = Self.value(record) else { return }
            seen[name] = Sighting(endpoint: result.endpoint, entry: LocalEntry(name: name, value: value))
        }
        for (name, route) in routes {
            if let sighting = sighted[name] {
                route.lead(to: sighting.endpoint)
            } else if !route.isCarrying {
                route.stop()
                routes[name] = nil
            }
        }
        tellWatchers()
    }

    private func tellWatchers() {
        let entries = sighted.values.map(\.entry)
        for watcher in watchers.values { watcher.yield(entries) }
    }

    private func arrived(_ connection: NWConnection) {
        guard isAllowed, let port = port.flatMap(NWEndpoint.Port.init(rawValue:)), arrivals.count < Self.arrivalsAtOnce else { return connection.cancel() }
        let near = NWConnection(host: .ipv4(.loopback), port: port, using: .udp)
        let splice = Splice(near: near, far: connection) { [weak self] splice in
            Task { await self?.arrivalEnded(splice) }
        }
        arrivals[ObjectIdentifier(splice)] = splice
        splice.start()
    }

    private func arrivalEnded(_ splice: Splice) {
        arrivals[ObjectIdentifier(splice)] = nil
    }

    private static func service(_ entry: LocalEntry) -> NWListener.Service {
        NWListener.Service(name: entry.name, type: serviceType, domain: nil, txtRecord: record(entry.value))
    }

    static func record(_ value: Data) -> NWTXTRecord {
        var record = NWTXTRecord()
        for (index, start) in stride(from: 0, to: value.count, by: chunkBytes).enumerated() {
            record.setEntry(.data(value.subdata(in: start..<min(start + chunkBytes, value.count))), for: String(index))
        }
        return record
    }

    static func value(_ record: NWTXTRecord) -> Data? {
        var value = Data()
        var index = 0
        while let chunk = chunk(record.getEntry(for: String(index))) {
            value.append(chunk)
            index += 1
        }
        return value.isEmpty ? nil : value
    }

    private static func chunk(_ entry: NWTXTRecord.Entry?) -> Data? {
        switch entry {
        case .data(let bytes): bytes
        case .string(let text): Data(text.utf8)
        default: nil
        }
    }
}
#endif
