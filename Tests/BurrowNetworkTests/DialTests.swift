import BurrowCore
import BurrowNetwork
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct DialTests {
    @Test func cancellingAWaitForALinkEndsItAtOnce() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let bob = try await net.device()
        await bob.network.close()
        let network = alice.network
        let peer = bob.peer
        let waiting = Task { try await network.link(to: peer) }
        try await Task.sleep(for: .seconds(1))
        let started = ContinuousClock.now
        waiting.cancel()
        await #expect(throws: ChannelError.self) { try await waiting.value }
        #expect(ContinuousClock.now - started < .seconds(5))
        await net.stop()
    }

    @Test func aDialThatNeverGetsAnAddressEndsAtItsLimitAndLeavesTheOtherSideFree() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device(addresses: StalledAddresses(), dialLimit: .seconds(2))
        let bob = try await net.device()
        let started = ContinuousClock.now
        await #expect(throws: ChannelError.self) { try await alice.network.link(to: bob.peer) }
        #expect(ContinuousClock.now - started < .seconds(10))
        let link = try await bob.network.link(to: alice.peer)
        #expect(link.peer == alice.peer)
        await net.stop()
    }

    @Test func aDialThatHasNotReachedThePeerGivesWayToTheirs() async throws {
        let net = try await TestNetwork.start()
        let ids = [DeviceID.random(), .random()].sorted()
        let (asked, ask) = AsyncStream<Void>.makeStream()
        let alice = try await net.device(id: ids[0], addresses: StalledAddresses(asked: ask), dialLimit: .seconds(90))
        let bob = try await net.device(id: ids[1])
        let network = alice.network
        let peer = bob.peer
        let stalled = Task { try await network.link(to: peer) }
        var lookups = asked.makeAsyncIterator()
        _ = await lookups.next()
        let started = ContinuousClock.now
        let link = try await bob.network.link(to: alice.peer)
        #expect(link.peer == alice.peer)
        #expect(try await stalled.value.peer == bob.peer)
        #expect(ContinuousClock.now - started < .seconds(10))
        await net.stop()
    }
}

private struct StalledAddresses: AddressBook {
    var asked: AsyncStream<Void>.Continuation?

    func address(of peer: PeerDevice) async -> DeviceAddress? {
        asked?.yield()
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        return nil
    }
}
