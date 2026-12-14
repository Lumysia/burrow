import BurrowCore
import BurrowNetwork
import BurrowShim
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct LinkTests {
    @Test func linkedDevicesTalkOnNamedChannels() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let link = try await alice.network.link(to: bob.peer)
        let channel = try await link.open("sync")
        try await channel.send(Data("hello".utf8))
        let bobLink = try #require(await first(bob.network.links))
        #expect(bobLink.peer == alice.peer)
        let bobChannel = try #require(await first(bobLink.incoming))
        #expect(bobChannel.name == "sync")
        #expect(try await firstMessage(bobChannel) == Data("hello".utf8))
        try await bobChannel.send(Data("hi back".utf8))
        #expect(try await firstMessage(channel) == Data("hi back".utf8))
        try bobChannel.sendDatagram(Data("ping".utf8))
        #expect(await first(channel.datagrams) == Data("ping".utf8))
        let paths = try #require(await first(channel.paths))
        #expect(paths.contains { $0.isSelected })
        await net.stop()
    }

    @Test func bothSidesSeeEachLinkOnce() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let link = try await alice.network.link(to: bob.peer)
        #expect(await first(alice.network.links)?.peer == bob.peer)
        #expect(await first(bob.network.links)?.peer == alice.peer)
        let again = try await alice.network.link(to: bob.peer)
        #expect(again as AnyObject === link as AnyObject)
        await net.stop()
    }

    @Test func unknownDeviceGetsNoLink() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        await net.forget(alice.peer)
        await #expect(throws: ChannelError.unreachable) { try await alice.network.link(to: bob.peer) }
        #expect(await first(bob.network.links, within: .seconds(1)) == nil)
        await net.stop()
    }

    @Test func impostorWithAnotherKeyIsRefused() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let impostor = try await net.impostor(claiming: bob.peer)
        await #expect(throws: ChannelError.unreachable) { try await alice.network.link(to: bob.peer) }
        #expect(await first(impostor.network.links, within: .seconds(1)) == nil)
        await net.stop()
    }

    @Test func relayOnlyDevicesHomeOnTheFirstRelayToAnswerAndLinkThroughIt() async throws {
        let net = try await TestNetwork.start(farRelay: .seconds(2))
        let started = ContinuousClock.now
        let alice = try await net.device(direct: false)
        #expect(ContinuousClock.now - started < .seconds(2))
        let bob = try await net.device(direct: false)
        #expect(await net.address(of: bob.peer) == DeviceAddress(endpoint: bob.network.address.endpoint, relays: [net.relayURL.absoluteString], direct: []))
        let channel = try await alice.network.link(to: bob.peer).open("rooms")
        let paths = try #require(await first(channel.paths))
        #expect(paths.allSatisfy { if case .relay = $0.route { true } else { false } })
        try await channel.send(Data([1, 2, 3]))
        let bobChannel = try #require(await firstChannel(bob.network.links))
        #expect(try await firstMessage(bobChannel) == Data([1, 2, 3]))
        await net.stop()
    }

    @Test func restartedDeviceLinksAgain() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        var bob = try await net.device()
        let first = try await alice.network.link(to: bob.peer).open("sync")
        bob = try await net.restart(bob)
        await expectFinished(first)
        let channel = try await alice.network.link(to: bob.peer).open("sync")
        try await channel.send(Data("back".utf8))
        let bobChannel = try #require(await firstChannel(bob.network.links))
        #expect(try await firstMessage(bobChannel) == Data("back".utf8))
        await net.stop()
    }

    @Test func classicalKeyExchangeIsRefusedBothWays() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let classical = try await ClassicalPeer.start(relay: net.relayURL.absoluteString, alpn: Data("burrow/1".utf8))
        let aliceAddress = try #require(await net.address(of: alice.peer))
        #expect(await classical.dial(to: EndpointAddress(id: aliceAddress.endpoint, relays: aliceAddress.relays, direct: aliceAddress.direct)) == false)
        let stranger = PeerDevice(person: .random(), device: .random())
        let address = await classical.address()
        await net.publish(stranger, at: DeviceAddress(endpoint: address.id, relays: address.relays, direct: address.direct))
        async let accepted = classical.acceptsOne()
        await #expect(throws: ChannelError.unreachable) { try await alice.network.link(to: stranger) }
        #expect(await accepted == false)
        await classical.close()
        await net.stop()
    }

    @Test func oversizedDatagramIsRefused() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let channel = try await alice.network.link(to: bob.peer).open("rooms")
        #expect(throws: ChannelError.self) { try channel.sendDatagram(Data(count: 1 << 16)) }
        await net.stop()
    }
}
