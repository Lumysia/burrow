import BurrowNetwork
import BurrowTestShim
import Foundation

package final class TestBoards: Sendable {
    package let dhtBootstrap: [String]
    package let nostrRelay: URL
    package let pkarrRelay: URL
    package let muteRelay: URL
    private let dht: LocalDht
    private let nostr: LocalBoardServer
    private let pkarr: LocalBoardServer
    private let mute: LocalBoardServer

    private init(dht: LocalDht, nostr: LocalBoardServer, pkarr: LocalBoardServer, mute: LocalBoardServer) throws(TestNetworkError) {
        guard let nostrRelay = URL(string: nostr.url()), let pkarrRelay = URL(string: pkarr.url()), let muteRelay = URL(string: mute.url()) else { throw .boardFailed }
        self.dht = dht
        self.nostr = nostr
        self.pkarr = pkarr
        self.mute = mute
        self.nostrRelay = nostrRelay
        self.pkarrRelay = pkarrRelay
        self.muteRelay = muteRelay
        dhtBootstrap = dht.bootstrap()
    }

    package static func start(dhtNodes: UInt32 = 5) async throws(TestNetworkError) -> TestBoards {
        guard let dht = try? await LocalDht.start(nodes: dhtNodes),
              let nostr = try? await LocalBoardServer.nostr(),
              let pkarr = try? await LocalBoardServer.pkarr(),
              let mute = try? await LocalBoardServer.muteNostr()
        else { throw .boardFailed }
        return try TestBoards(dht: dht, nostr: nostr, pkarr: pkarr, mute: mute)
    }

    package func settings(only kinds: Set<BoardKind> = Set(BoardKind.allCases), withMuteRelay: Bool = false, proxy: URL? = nil) -> BoardSettings {
        BoardSettings(
            mainlineDHT: kinds.contains(.mainlineDHT),
            dhtBootstrap: dhtBootstrap,
            nostrRelays: kinds.contains(.nostr) ? (withMuteRelay ? [muteRelay] : []) + [nostrRelay] : [],
            pkarrRelays: kinds.contains(.pkarr) ? [pkarrRelay] : [],
            proxy: proxy
        )
    }

    package func stop() async {
        await nostr.stop()
        await pkarr.stop()
        await mute.stop()
        await dht.stop()
    }
}
