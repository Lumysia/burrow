import BurrowCore
import BurrowShim
import Foundation

package struct NetworkCheck: Sendable {
    package static let reportLimit: Duration = .seconds(10)
    package static let homeLimit: Duration = .seconds(3)
    package static let healthPause: Duration = .seconds(20)

    let servers: [ServerList: [URL]]
    let refused: [ServerList: [URL]]
    let proxy: URL?
    let network: IrohNetwork
    let boards: Boards

    package init(servers: [ServerList: [URL]], refused: [ServerList: [URL]] = [:], proxy: URL? = nil, network: IrohNetwork, boards: Boards) {
        self.servers = servers
        self.refused = refused
        self.proxy = proxy
        self.network = network
        self.boards = boards
    }

    package func health(every pause: Duration = healthPause) -> AsyncStream<[ServerHealth]> {
        let (rounds, show) = AsyncStream<[ServerHealth]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let checking = Task {
            var known: [ServerList: [URL: ServerHealth]] = [:]
            while !Task.isCancelled {
                let address = network.address
                for await answer in answers() {
                    known[answer.list, default: [:]][answer.url] = answer
                    show.yield(ordered(known))
                }
                _ = await network.addressChanged(from: address, within: pause)
            }
        }
        show.onTermination = { _ in checking.cancel() }
        return rounds
    }

    package func report(proxy use: NetworkReport.ProxyUse, localAccess: NetworkReport.LocalAccess) async -> NetworkReport {
        async let dhtNodes = boards.dhtNodes()
        async let peers = network.linkedPaths()
        async let measured = proxy != nil ? nil : network.endpoint.netReport(withinMs: UInt64(Self.reportLimit / .milliseconds(1)))
        _ = await network.reachable(within: Self.homeLimit)
        var known: [ServerList: [URL: ServerHealth]] = [:]
        for await answer in answers() { known[answer.list, default: [:]][answer.url] = answer }
        let paths = await measured
        return NetworkReport(
            servers: ordered(known),
            dhtNodes: await dhtNodes,
            directPaths: network.isRelayOnly ? nil : paths.map(NetworkReport.DirectPaths.init),
            isSignInNeeded: paths?.signInPage ?? false,
            proxy: use,
            localAccess: localAccess,
            isRelayOnly: network.isRelayOnly,
            peers: await peers
        )
    }

    private func answers() -> AsyncStream<ServerHealth> {
        let (answers, answer) = AsyncStream<ServerHealth>.makeStream()
        let asking = Task {
            let bridge = try? await ProxyBridge.started(for: proxy)
            await withTaskGroup(of: Void.self) { group in
                for list in ServerList.allCases {
                    for url in refused[list, default: []] { answer.yield(ServerHealth(list: list, url: url, state: .invalid)) }
                    for url in servers[list, default: []] {
                        group.addTask { answer.yield(await health(of: url, in: list, through: bridge)) }
                    }
                }
            }
            bridge?.stop()
            answer.finish()
        }
        answer.onTermination = { if case .cancelled = $0 { asking.cancel() } }
        return answers
    }

    private func health(of url: URL, in list: ServerList, through bridge: ProxyBridge?) async -> ServerHealth {
        guard proxy == nil || bridge != nil else { return ServerHealth(list: list, url: url, state: .unreachable) }
        if list == .nostrRelays, let latency = await boards.nostrLatency(of: url) {
            return ServerHealth(list: list, url: url, state: .connected, latency: latency)
        }
        let latency = await ServerProbe.latency(of: url, for: list, through: bridge)
        let home = list == .relays ? network.homeRelays().first { $0.address == url.serverAddress } : nil
        let state: ServerHealth.State = home?.isConnected == true ? .connected : latency == nil ? .unreachable : .reachable
        return ServerHealth(list: list, url: url, state: state, latency: latency, isHome: home != nil)
    }

    private func ordered(_ known: [ServerList: [URL: ServerHealth]]) -> [ServerHealth] {
        ServerList.allCases.flatMap { list in (servers[list, default: []] + refused[list, default: []]).compactMap { known[list]?[$0] } }
    }
}

package enum ServerProbe {
    package static func probe(_ url: URL, for list: ServerList, proxy: URL?) async -> ProbeResult {
        guard list.accepts(url) else { return .unreachable("not a server address for this list") }
        let bridge: ProxyBridge?
        do {
            bridge = try await ProxyBridge.started(for: proxy)
        } catch {
            return .unreachable("the proxy could not start")
        }
        defer { bridge?.stop() }
        return await latency(of: url, for: list, through: bridge).map(ProbeResult.reachable) ?? .unreachable("no answer")
    }

    static func latency(of url: URL, for list: ServerList, through bridge: ProxyBridge?) async -> Duration? {
        let text = url.absoluteString
        let millis = switch list {
        case .relays: await probeRelay(url: text, proxy: bridge?.url())
        case .nostrRelays: await (try? Nostr(relays: [text], proxy: bridge?.url()))?.probe(relay: text)
        case .pkarrRelays: await (try? Pkarr(relays: [text], proxy: bridge?.url()))?.probe(relay: text)
        }
        return millis.map { .milliseconds($0) }
    }
}

extension NetworkReport.DirectPaths {
    init(_ report: NetReport) {
        let varies = [report.udpV4 ? report.portVariesV4 : nil, report.udpV6 ? report.portVariesV6 : nil].compactMap(\.self)
        self.init(ipv4: report.udpV4, ipv6: report.udpV6, portVaries: varies.isEmpty ? nil : varies.allSatisfy(\.self))
    }
}
