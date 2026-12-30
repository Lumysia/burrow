@testable import BurrowNetwork
import BurrowCore
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct RelayOnlyTests {
    @Test func turnedOnWhileRunningItLeavesDirectPathsAndTellsNoAddress() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        _ = try await alice.network.link(to: bob.peer).open("sync")
        #expect(!alice.network.address.direct.isEmpty)

        await alice.network.set(relayOnly: true)
        let address = await alice.network.reachable()
        #expect(address.direct.isEmpty)
        #expect(!address.relays.isEmpty)
        let channel = try await alice.network.link(to: bob.peer).open("sync")
        let paths = try #require(await first(channel.paths))
        #expect(paths.allSatisfy { if case .relay = $0.route { true } else { false } })

        await alice.network.set(relayOnly: false)
        #expect(!(await alice.network.reachable()).direct.isEmpty)
        await net.stop()
    }

    @Test(arguments: [false, true])
    func aPeersOwnRelayIsContactedOnlyWithoutTheSwitch(_ relayOnly: Bool) async throws {
        let net = try await TestNetwork.start()
        let theirs = HangingUpRelay()
        let alice = try await net.device()
        let bob = try await net.device()
        let relay = theirs.url.absoluteString.replacing("wss://", with: "http://")
        await net.publish(bob.peer, at: DeviceAddress(endpoint: bob.network.address.endpoint, relays: [relay], direct: []))
        await alice.network.set(relayOnly: relayOnly)
        await #expect(throws: ChannelError.unreachable) { try await alice.network.link(to: bob.peer) }
        #expect((theirs.hangUps == 0) == relayOnly)
        theirs.stop()
        await net.stop()
    }

    @Test func onlyThisDevicesRelaysAndTheDefaultsAreDialed() throws {
        let mine = try #require(URL(string: "https://relay.example.org"))
        let standard = try #require(RelayServer.defaults.first).absoluteString
        let there = DeviceAddress(endpoint: Data(), relays: ["https://relay.example.org./", "https://elsewhere.example.net/", standard], direct: ["192.0.2.7:4433"])
        let settings = EndpointSettings(relays: [RelayServer(url: mine)], direct: false)
        #expect(settings.dialable(there) == DeviceAddress(endpoint: Data(), relays: ["https://relay.example.org./", standard], direct: []))
        #expect(settings.dialable(DeviceAddress(endpoint: Data(), relays: ["https://elsewhere.example.net/"], direct: ["192.0.2.7:4433"])) == nil)
        #expect(EndpointSettings(relays: [RelayServer(url: mine)]).dialable(there) == there)
    }

    @Test func theMainlineDHTStopsAndStartsWhileRunning() async throws {
        let test = try await TestBoards.start()
        let boards = try await Boards.start(test.settings())
        #expect(boards.boards.map(\.kind).contains(.mainlineDHT))
        try await boards.setMainlineDHT(false)
        #expect(!boards.boards.map(\.kind).contains(.mainlineDHT))
        try await boards.setMainlineDHT(true)
        #expect(boards.boards.map(\.kind).filter { $0 == .mainlineDHT }.count == 1)
        await test.stop()
    }
}
