import BurrowCore
import BurrowNetwork
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct NetworkCheckTests {
    static let deadServer = URL(string: "http://127.0.0.1:9/")!

    @Test func theReportCoversRelaysBoardsAndLinkedPeers() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let alice = try await net.device()
        let bob = try await net.device()
        _ = try await alice.network.link(to: bob.peer).open("sync")
        let report = await NetworkCheck.report(
            relays: [RelayServer(url: net.relayURL), RelayServer(url: Self.deadServer)],
            proxy: nil,
            network: alice.network,
            boards: try await Boards.start(boards.settings(only: [.nostr, .pkarr]))
        )
        let health = Dictionary(report.items.map { ($0.name, $0.health) }, uniquingKeysWith: { first, _ in first })
        #expect(health["This device"] == .working)
        #expect(health["Relay \(net.relayURL.absoluteString)"] == .working)
        #expect(health["Relay \(Self.deadServer.absoluteString)"] == .failing("no answer"))
        #expect(health["Nostr \(boards.nostrRelay.absoluteString)"] == .working)
        #expect(health["pkarr \(boards.pkarrRelay.absoluteString)"] == .working)
        #expect(report.peers[bob.peer]?.contains { $0.isSelected } == true)
        await boards.stop()
        await net.stop()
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
