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
}
