@testable import BurrowNetwork
import BurrowCore
import BurrowShim
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct NetworkCheckTests {
    static let deadServer = URL(string: "http://127.0.0.1:9/")!
    static let notAServer = URL(string: "relay.example")!

    private func check(_ net: TestNetwork, _ test: TestBoards, _ network: IrohNetwork) async throws -> NetworkCheck {
        NetworkCheck(
            servers: [.relays: [net.relayURL, Self.deadServer], .nostrRelays: [test.nostrRelay], .pkarrRelays: [test.pkarrRelay]],
            refused: [.relays: [Self.notAServer]],
            network: network,
            boards: try await Boards.start(test.settings(only: [.nostr, .pkarr]))
        )
    }

    @Test func theReportCoversEveryServerAndLinkedPeers() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let alice = try await net.device()
        let bob = try await net.device()
        _ = try await alice.network.link(to: bob.peer).open("sync")
        let report = try await check(net, boards, alice.network).report(proxy: .none, localAccess: .off)
        #expect(report.servers.map(\.url) == [net.relayURL, Self.deadServer, Self.notAServer, boards.nostrRelay, boards.pkarrRelay])
        #expect(report.servers.map(\.state) == [.connected, .unreachable, .invalid, .connected, .reachable])
        #expect(report.servers.map(\.isHome) == [true, false, false, false, false])
        #expect(report.servers.map { $0.latency != nil } == [true, false, false, true, true])
        #expect(report.dhtNodes == nil)
        #expect(!report.isRelayOnly)
        #expect(report.peers[bob.peer]?.contains { $0.isSelected } == true)
        await boards.stop()
        await net.stop()
    }

    @Test func healthFollowsARelayThatGoesAway() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let alice = try await net.device()
        var stopped = false
        for await servers in try await check(net, boards, alice.network).health(every: .milliseconds(200)) {
            let relay = servers.first { $0.url == net.relayURL }
            if !stopped, servers.count == 5 {
                #expect(relay?.state == .connected)
                await net.stop()
                stopped = true
            }
            if stopped, relay?.state == .unreachable { break }
        }
        #expect(stopped)
        await alice.network.close()
        await boards.stop()
    }

    @Test func theOutlookSaysWhatTheAnswersMean() {
        let relay = ServerHealth(list: .relays, url: Self.deadServer, state: .reachable)
        let gone = ServerHealth(list: .relays, url: Self.deadServer, state: .unreachable)
        let steady = NetworkReport.DirectPaths(ipv4: true, ipv6: false, portVaries: false)
        let varying = NetworkReport.DirectPaths(ipv4: true, ipv6: false, portVaries: true)
        let unmeasured = NetworkReport.DirectPaths(NetReport(udpV4: true, udpV6: false, portVariesV4: nil, portVariesV6: nil, signInPage: nil))
        let none = NetworkReport.DirectPaths(ipv4: false, ipv6: false, portVaries: false)
        #expect(NetworkReport(servers: [gone], directPaths: steady).outlook == .cutOff)
        #expect(NetworkReport(servers: [gone], isSignInNeeded: true).outlook == .signInNeeded)
        #expect(NetworkReport(servers: [relay], directPaths: steady).outlook == .directLikely)
        #expect(NetworkReport(servers: [relay], directPaths: varying).outlook == .directUncertain)
        #expect(NetworkReport(servers: [relay], directPaths: unmeasured).outlook == .directUncertain)
        #expect(NetworkReport(servers: [relay]).outlook == .directUncertain)
        #expect(NetworkReport(servers: [relay], directPaths: none).outlook == .relayed)
        #expect(NetworkReport(servers: [relay], directPaths: steady, proxy: .used).outlook == .relayed)
        #expect(NetworkReport(servers: [relay], directPaths: steady, isRelayOnly: true).outlook == .relayed)
    }

    @Test func aServerIsProbedBeforeItIsAdded() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        #expect(await isReachable(ServerProbe.probe(net.relayURL, for: .relays, proxy: nil)))
        #expect(await isReachable(ServerProbe.probe(boards.nostrRelay, for: .nostrRelays, proxy: nil)))
        #expect(await isReachable(ServerProbe.probe(boards.pkarrRelay, for: .pkarrRelays, proxy: nil)))
        #expect(await !isReachable(ServerProbe.probe(Self.deadServer, for: .relays, proxy: nil)))
        #expect(await !isReachable(ServerProbe.probe(boards.pkarrRelay, for: .nostrRelays, proxy: nil)))
        await boards.stop()
        await net.stop()
    }

    func isReachable(_ result: ProbeResult) -> Bool {
        if case .reachable = result { true } else { false }
    }
}
