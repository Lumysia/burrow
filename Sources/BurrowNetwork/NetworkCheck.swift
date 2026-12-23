import BurrowCore
import BurrowShim
import Foundation

package enum NetworkCheck {
    package static func report(relays: [RelayServer], proxy: URL?, network: IrohNetwork, boards: Boards, refused: [ServerList: [URL]] = [:], isProxyScriptUnread: Bool = false) async -> NetworkReport {
        let bridge = try? await ProxyBridge.started(for: proxy)
        async let relayItems = withTaskGroup(of: NetworkReport.Item.self) { group in
            for relay in relays {
                group.addTask {
                    NetworkReport.Item(relay: relay.url, await probeRelay(url: relay.url.absoluteString, proxy: bridge?.url()))
                }
            }
            return await group.reduce(into: []) { $0.append($1) }.sorted { $0.name < $1.name }
        }
        async let boardItems = boards.probe()
        async let peers = network.linkedPaths()
        let address = network.address
        let device = NetworkReport.Item(
            name: "This device",
            health: address.relays.isEmpty ? .failing("no relay reached") : .working,
            detail: (address.relays.map { "relay \($0)" } + ["\(address.direct.count) direct addresses", proxy == nil ? "no proxy" : "through a proxy"]).joined(separator: ", ")
        )
        let refusedItems = ServerList.allCases.flatMap { list in
            refused[list, default: []].map { NetworkReport.Item(name: $0.absoluteString, health: .failing("not a server address"), detail: "skipped in \(list.rawValue)") }
        }
        let proxyItems = isProxyScriptUnread ? [NetworkReport.Item(name: "System proxy", health: .failing("proxy script not readable"), detail: "going without a proxy")] : []
        let report = NetworkReport(items: [device] + proxyItems + (await relayItems) + (await boardItems) + refusedItems, peers: await peers)
        bridge?.stop()
        return report
    }
}

package enum ServerProbe {
    package static func probe(_ url: URL, for list: ServerList, proxy: URL?) async -> ProbeResult {
        let bridge: ProxyBridge?
        do {
            bridge = try await ProxyBridge.started(for: proxy)
        } catch {
            return .unreachable("the proxy could not start")
        }
        defer { bridge?.stop() }
        let probes: [Probe]
        switch list {
        case .relays:
            probes = [await probeRelay(url: url.absoluteString, proxy: bridge?.url())]
        case .nostrRelays:
            probes = (try? await Nostr(relays: [url.absoluteString], proxy: bridge?.url()).probe()) ?? []
        case .pkarrRelays:
            probes = (try? await Pkarr(relays: [url.absoluteString], proxy: bridge?.url()).probe()) ?? []
        }
        guard let probe = probes.first else { return .unreachable("not a server address for this list") }
        return probe.reached ? .reachable(latency: .milliseconds(probe.millis)) : .unreachable("no answer")
    }
}

extension NetworkReport.Item {
    init(relay: URL, _ probe: Probe) {
        self.init(name: "Relay \(relay.absoluteString)", health: probe.reached ? .working : .failing("no answer"), detail: "\(probe.millis) ms")
    }
}
