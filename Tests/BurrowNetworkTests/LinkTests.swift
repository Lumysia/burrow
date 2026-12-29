import BurrowCore
import BurrowNetwork
import BurrowShim
import BurrowTestNetwork
import BurrowTestShim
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

    @Test func relayOnlyDevicesLinkThroughTheRelay() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device(direct: false)
        let bob = try await net.device(direct: false)
        #expect(await net.address(of: bob.peer)?.direct == [])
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
        #expect(await classical.dial(to: PeerAddress(id: aliceAddress.endpoint, relays: aliceAddress.relays, direct: aliceAddress.direct)) == false)
        let stranger = PeerDevice(person: .random(), device: .random())
        let address = await classical.address()
        await net.publish(stranger, at: DeviceAddress(endpoint: address.id, relays: address.relays, direct: address.direct))
        async let accepted = classical.acceptsOne()
        await #expect(throws: ChannelError.unreachable) { try await alice.network.link(to: stranger) }
        #expect(await accepted == false)
        await classical.close()
        await net.stop()
    }

    @Test func framesArriveWholeOnTheirOwnChannel() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let link = try await alice.network.link(to: bob.peer)
        let (one, two) = (try await link.open("one"), try await link.open("two"))
        for channel in [one, two] { try await channel.send(Data(channel.name.rawValue.utf8)) }
        let bobLink = try #require(await first(bob.network.links))
        var arriving: [ChannelName: any LinkChannel] = [:]
        for await channel in bobLink.incoming {
            arriving[channel.name] = channel
            if arriving.count == 2 { break }
        }
        let picture = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        #expect(try await two.sendFrame(picture, within: .seconds(20)))
        #expect(await first(try #require(arriving["two"]).frames) == picture)
        #expect(try await one.sendFrame(Data("small".utf8), within: .seconds(20)))
        #expect(await first(try #require(arriving["one"]).frames) == Data("small".utf8))
        await #expect(throws: ChannelError.tooLarge(limit: FrameLimit.bytes)) { try await one.sendFrame(Data(count: 1 << 20), within: .seconds(1)) }
        let load = try #require(one.load)
        #expect(load.packetsSent > 0 && load.datagramRoom <= 64 << 10)
        await net.stop()
    }

    @Test func framesNobodyReadsDontHoldUpTheOthers() async throws {
        let config = { EndpointConfig(secretKey: Randomness.bytes(32), alpn: Data("burrow/1".utf8), relays: [], proxy: nil, direct: true, keepAliveMs: 5_000, idleTimeoutMs: 30_000, congestion: .bbr3, datagramQueue: 64 << 10) }
        let (near, far) = (try await Endpoint.bind(config: config()), try await Endpoint.bind(config: config()))
        async let accepted = far.accept()
        let sending = try await near.connect(to: far.address())
        let receiving = try #require(await accepted)
        for _ in 0..<40 { #expect(try await sending.sendFrame(tag: 1, frame: Data([1]), priority: 0, withinMs: 20_000)) }
        #expect(try await sending.sendFrame(tag: 2, frame: Data([1]), priority: 0, withinMs: 0) == false)
        #expect(try await sending.sendFrame(tag: 2, frame: Data([2]), priority: 0, withinMs: 20_000))
        #expect(await receiving.frames(tag: 2).next() == Data([2]))
        await near.close()
        await far.close()
    }

    @Test func aFrameNobodyReadsIsNotKept() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let channel = try await alice.network.link(to: bob.peer).open("one")
        let bobChannel = try #require(await firstChannel(bob.network.links))
        #expect(try await channel.sendFrame(Data("unread".utf8), within: .seconds(20)))
        try await Task.sleep(for: .milliseconds(2_500))
        async let read = first(bobChannel.frames)
        #expect(try await channel.sendFrame(Data("read".utf8), within: .seconds(Int64.max)))
        #expect(await read == Data("read".utf8))
        await net.stop()
    }

    @Test func aFramesTimeIsRoundedUpAndCapped() {
        #expect(FrameLimit.milliseconds(.microseconds(500)) == 1)
        #expect(FrameLimit.milliseconds(.seconds(-1)) == 0)
        #expect(FrameLimit.milliseconds(.seconds(Int64.max)) == 30_000)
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
