import BurrowCore
import BurrowNetwork
import BurrowTestNetwork
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(2)))
struct HostilePeerTests {
    @Test func aDialerThatFallsSilentHoldsUpNobodyElse() async throws {
        let net = try await TestNetwork.start()
        let bob = try await net.device()
        let direct = try #require(bob.network.address.direct.first { $0.contains(".") })
        let port = try #require(direct.split(separator: ":").last.flatMap { UInt16($0) })
        let route = try #require(LoopbackHop(to: port, answers: false))
        let silent = try await net.device(addresses: OnlyAddress(DeviceAddress(endpoint: bob.network.address.endpoint, relays: [], direct: ["127.0.0.1:\(route.port)"])), dialLimit: .seconds(30))
        let peer = bob.peer
        let dialing = Task { try await silent.network.link(to: peer) }
        try await Task.sleep(for: .seconds(1))
        let carol = try await net.device()
        let linked = try await within(.seconds(5)) { try await carol.network.link(to: peer).peer }
        #expect(linked == peer)
        dialing.cancel()
        route.stop()
        await net.stop()
    }

    @Test func closingAChannelDoesNotWaitForThePeer() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let channel = try await alice.network.link(to: bob.peer).open("sync")
        try await channel.send(Data("hi".utf8))
        let theirs = try #require(await firstChannel(bob.network.links))
        async let ended: Void = expectFinished(channel, within: .seconds(5))
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await within(.seconds(5)) { await channel.close() } != nil)
        await ended
        #expect(try await firstMessage(theirs) == Data("hi".utf8))
        await net.stop()
    }

    @Test func closingAChannelEndsASendThePeerNeverReads() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let channel = try await alice.network.link(to: bob.peer).open("sync")
        let sending = Task<Void, any Error> {
            while true { try await channel.send(Data(count: LinkProtocol.messageLimit)) }
        }
        _ = try #require(await firstChannel(bob.network.links))
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await within(.seconds(5)) { channel.setPriority(.background) } != nil)
        #expect(try await within(.seconds(5)) { await channel.close() } != nil)
        let outcome = try await within(.seconds(5)) { await sending.result }
        #expect(throws: ChannelError.closed) { try #require(outcome).get() }
        await net.stop()
    }

    @Test func messagesNobodyReadsHoldTheSenderBack() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let channel = try await alice.network.link(to: bob.peer).open("sync")
        let sent = Mutex(0)
        let count = 8
        let sending = Task<Void, any Error> {
            for number in 0..<count {
                try await channel.send(Data(repeating: UInt8(number), count: LinkProtocol.messageLimit))
                sent.withLock { $0 += 1 }
            }
        }
        let theirs = try #require(await firstChannel(bob.network.links))
        try await Task.sleep(for: .seconds(3))
        #expect(sent.withLock { $0 } <= 1)
        var arrived: [UInt8] = []
        for try await message in theirs.messages {
            #expect(message.count == LinkProtocol.messageLimit)
            arrived += message.prefix(1)
            if arrived.count == count { break }
        }
        #expect(arrived == (0..<count).map(UInt8.init))
        try await sending.value
        await net.stop()
    }

    @Test func messagesSentRightBeforeTheLinkEndedCanStillBeRead() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        let link = try await alice.network.link(to: bob.peer)
        let channel = try await link.open("sync")
        try await channel.send(Data("one".utf8))
        try await channel.send(Data("two".utf8))
        let theirs = try #require(await firstChannel(bob.network.links))
        try await Task.sleep(for: .milliseconds(500))
        await link.close()
        await #expect(throws: ChannelError.closed) {
            var arrived: [Data] = []
            defer { #expect(arrived == [Data("one".utf8), Data("two".utf8)]) }
            for try await message in theirs.messages { arrived.append(message) }
        }
        await net.stop()
    }
}

private struct OnlyAddress: AddressBook {
    let address: DeviceAddress

    init(_ address: DeviceAddress) {
        self.address = address
    }

    func addresses(of peer: PeerDevice) -> AsyncStream<DeviceAddress> {
        AsyncStream { found in
            found.yield(address)
            found.finish()
        }
    }
}
