import BurrowCore
import BurrowNetwork
import BurrowTestSupport
import Testing

@Suite(.timeLimit(.minutes(1)))
struct LinkKeeperTests {
    @Test func waitsLongerAfterEachFailureUpToTheLongest() {
        let pace = LinkKeeper.Pace(sweep: .seconds(180), longest: .seconds(1800))
        #expect([1, 2, 3, 4, 5, 40].map(pace.wait(afterFailures:)) == [180, 360, 720, 1440, 1800, 1800].map { Duration.seconds($0) })
    }

    @Test func linksAWantedPeerOnceItComesOnline() async throws {
        let memory = MemoryNetwork()
        let alice = PeerDevice(person: .random(), device: .random())
        let bob = PeerDevice(person: .random(), device: .random())
        let bobNode = memory.node(for: bob)
        await memory.setOnline(false, bob)
        let keeper = LinkKeeper(network: memory.node(for: alice), pace: .init(sweep: .milliseconds(20), longest: .milliseconds(40)))
        await keeper.keep([bob])
        try await Task.sleep(for: .milliseconds(100))
        await memory.setOnline(true, bob)
        #expect(await first(bobNode.links, within: .seconds(5))?.peer == alice)
        await keeper.stop()
    }

    @Test func dialsAWantedPeerAtOnceWhenToldItsAddressChanged() async throws {
        let memory = MemoryNetwork()
        let alice = PeerDevice(person: .random(), device: .random())
        let bob = PeerDevice(person: .random(), device: .random())
        let bobNode = memory.node(for: bob)
        await memory.setOnline(false, bob)
        let keeper = LinkKeeper(network: memory.node(for: alice), pace: .init(sweep: .seconds(600), longest: .seconds(600)))
        await keeper.keep([bob])
        try await Task.sleep(for: .milliseconds(100))
        await memory.setOnline(true, bob)
        await keeper.retry(bob)
        #expect(await first(bobNode.links, within: .seconds(5))?.peer == alice)
        await keeper.stop()
    }

    @Test func aLostLinkIsDialedAgainAtOnceNotAtTheNextSweep() async throws {
        let memory = MemoryNetwork()
        let alice = PeerDevice(person: .random(), device: .random())
        let bob = PeerDevice(person: .random(), device: .random())
        let aliceNode = memory.node(for: alice)
        let bobNode = memory.node(for: bob)
        let router = ChannelRouter(aliceNode)
        router.start()
        let keeper = LinkKeeper(network: aliceNode, pace: .init(sweep: .seconds(600), longest: .seconds(600)))
        let redial = Task { for await peer in router.lost { await keeper.retry(peer) } }
        await keeper.keep([bob])
        let linked = try #require(await first(bobNode.links, within: .seconds(5)))
        await linked.close()
        #expect(await first(bobNode.links, within: .seconds(5))?.peer == alice)
        redial.cancel()
        await keeper.stop()
    }

    @Test func leavesAnUnwantedPeerAlone() async throws {
        let memory = MemoryNetwork()
        let alice = PeerDevice(person: .random(), device: .random())
        let bob = PeerDevice(person: .random(), device: .random())
        let bobNode = memory.node(for: bob)
        let keeper = LinkKeeper(network: memory.node(for: alice), pace: .init(sweep: .seconds(600), longest: .seconds(600)))
        await keeper.retry(bob)
        #expect(await first(bobNode.links, within: .milliseconds(200)) == nil)
        await keeper.stop()
    }
}
