import BurrowCore
import BurrowNetwork
import BurrowTestNetwork
import BurrowTestShim
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct ProxyTests {
    @Test(arguments: [ProxyKind.http, .socks5])
    func linksGoThroughASlowAndRefusingProxyOverTheRelay(kind: ProxyKind) async throws {
        let net = try await TestNetwork.start()
        let proxy = try await TestProxy.start(kind, opening: .milliseconds(3500), refusingEvery: 3)
        let alice = try await net.device(direct: false, proxy: proxy.url)
        let bob = try await net.device(direct: false, proxy: proxy.url)
        #expect(await net.address(of: bob.peer)?.direct == [])
        let channel = try await alice.network.link(to: bob.peer).open("sync")
        try await channel.send(Data("via proxy".utf8))
        let bobChannel = try #require(await firstChannel(bob.network.links))
        #expect(try await firstMessage(bobChannel) == Data("via proxy".utf8))
        #expect(proxy.tunnels >= 2)
        await net.stop()
    }

    @Test func devicesBehindAProxyStillGoDirect() async throws {
        let net = try await TestNetwork.start()
        let proxy = try await TestProxy.start()
        let alice = try await net.device(proxy: proxy.url)
        let bob = try await net.device(proxy: proxy.url)
        #expect(await net.address(of: bob.peer)?.direct.isEmpty == false)
        let channel = try await alice.network.link(to: bob.peer).open("rooms")
        let direct = await first(channel.paths, where: { paths in paths.contains { $0.route == .direct && $0.isSelected } })
        #expect(direct != nil)
        #expect(proxy.tunnels >= 1)
        await net.stop()
    }

    @Test func aDeadProxyMeansNoRelay() async throws {
        let net = try await TestNetwork.start()
        let proxy = try await TestProxy.start()
        proxy.stop()
        await #expect(throws: TestNetworkError.noAddress) { try await net.device(proxy: proxy.url) }
        await net.stop()
    }

    @Test func boardsGoThroughTheProxyWithoutTheDHT() async throws {
        let boards = try await TestBoards.start()
        let proxy = try await TestProxy.start()
        let proxied = try await Boards.start(boards.settings(proxy: proxy.url))
        #expect(Set(proxied.boards.map(\.kind)) == [.nostr, .pkarr])
        let slot = BoardSlot(secret: Data(repeating: 3, count: 32))
        try await proxied.put(Data("hidden".utf8), sequence: 1, at: slot)
        #expect(await proxied.read(slot).records.first?.value == Data("hidden".utf8))
        #expect(proxy.tunnels == 3)
        proxy.stop()
        let cut = try await Boards.start(boards.settings(proxy: proxy.url))
        await #expect(throws: BoardError.unreachable) { try await cut.put(Data("x".utf8), sequence: 2, at: slot) }
        await boards.stop()
    }
}
