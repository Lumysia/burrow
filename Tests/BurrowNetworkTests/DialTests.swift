import BurrowCore
import BurrowNetwork
import BurrowShim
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

    @Test func aRestartedDeviceIsReachedDirectlyWhereItWasBefore() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let (bob, before) = try await startedAndClosed(on: net)
        #expect(!before.direct.isEmpty)
        let back = try await net.device(bob, directory: OpenDirectory())
        await net.publish(bob.peer, at: DeviceAddress(endpoint: before.endpoint, relays: [], direct: before.direct))
        #expect(try await alice.network.link(to: bob.peer).peer == bob.peer)
        await back.network.close()
        await net.stop()
    }

    private func startedAndClosed(on net: TestNetwork) async throws -> (LocalDevice, DeviceAddress) {
        let device = try await net.device()
        let address = device.network.address
        await device.network.close()
        return (device.local, address)
    }

    @Test func aDeviceWhosePortIsTakenStillComesUp() async throws {
        let net = try await TestNetwork.start()
        let alice = try await net.device()
        let second = try await net.device(alice.local, directory: OpenDirectory())
        #expect(Set(second.network.address.direct).isDisjoint(with: alice.network.address.direct))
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

    @Test func devicesDialingEachOtherAtAnyMomentShareOneLink() async throws {
        let net = try await TestNetwork.start()
        let counts = try await withThrowingTaskGroup(of: [Int].self) { group in
            for round in 0..<24 {
                group.addTask {
                    let alice = try await net.device()
                    let bob = try await net.device()
                    let counts = [alice, bob].map { device in Task { await device.network.links.reduce(0) { count, _ in count + 1 } } }
                    async let mine = alice.network.link(to: bob.peer)
                    try await Task.sleep(for: .milliseconds(round))
                    let theirs = try await bob.network.link(to: alice.peer)
                    #expect(try await mine.peer == bob.peer)
                    #expect(theirs.peer == alice.peer)
                    try await Task.sleep(for: .milliseconds(500))
                    #expect(await alice.network.linkedPaths().count == 1)
                    await alice.network.close()
                    await bob.network.close()
                    return [await counts[0].value, await counts[1].value]
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
        #expect(counts == Array(repeating: 1, count: 48))
        await net.stop()
    }

    @Test func aStuckDialIsTriedAgainBesideItselfWhenAsked() async throws {
        let net = try await TestNetwork.start()
        let bob = try await net.device()
        let (asked, ask) = AsyncStream<Void>.makeStream()
        let there = try #require(await net.address(of: bob.peer))
        let alice = try await net.device(addresses: StalledAddresses(asked: ask, then: there), dialLimit: .seconds(90))
        let started = ContinuousClock.now
        async let link = alice.network.link(to: bob.peer)
        var lookups = asked.makeAsyncIterator()
        _ = await lookups.next()
        await alice.network.dialAgain()
        #expect(try await link.peer == bob.peer)
        #expect(ContinuousClock.now - started < .seconds(10))
        await net.stop()
    }

    @Test func aDialMovesOnFromAnAddressWhereSomeoneElseAnswers() async throws {
        let net = try await TestNetwork.start()
        let bob = try await net.device()
        let mallory = try await net.device()
        let there = try #require(await net.address(of: bob.peer))
        let elsewhere = try #require(await net.address(of: mallory.peer))
        for found in [[elsewhere, there], [there, elsewhere]] {
            let alice = try await net.device(addresses: OpenLookup(found: found, apart: .milliseconds(300)), dialLimit: .seconds(20))
            #expect(try await alice.network.link(to: bob.peer).peer == bob.peer)
        }
        await net.stop()
    }

    @Test func someoneElseAtAnAddressDoesNotKeepThePeersOwnDialOut() async throws {
        let net = try await TestNetwork.start()
        let ids = [DeviceID.random(), .random()].sorted()
        let bob = try await net.device(id: ids[1])
        let quiet = try await SilentPeer.start()
        let alice = try await net.device(id: ids[0], addresses: OpenLookup(found: [quiet.address]), dialLimit: .seconds(30))
        let network = alice.network
        let peer = bob.peer
        let dialing = Task { try await network.link(to: peer) }
        await quiet.answered()
        let started = ContinuousClock.now
        #expect(try await bob.network.link(to: alice.peer).peer == alice.peer)
        #expect(try await dialing.value.peer == bob.peer)
        #expect(ContinuousClock.now - started < .seconds(8))
        await quiet.close()
        await net.stop()
    }

    @Test func aDialGoesOutAtEachAddressAsItIsFoundWhileTheLookupGoesOn() async throws {
        let net = try await TestNetwork.start()
        let bob = try await net.device()
        let there = try #require(await net.address(of: bob.peer))
        let gone = DeviceAddress(endpoint: there.endpoint, relays: [], direct: ["127.0.0.1:9"])
        let alice = try await net.device(addresses: OpenLookup(found: [gone, there]), dialLimit: .seconds(90))
        let started = ContinuousClock.now
        #expect(try await alice.network.link(to: bob.peer).peer == bob.peer)
        #expect(ContinuousClock.now - started < .seconds(10))
        await net.stop()
    }
}

private struct OpenLookup: AddressBook {
    let found: [DeviceAddress]
    var apart: Duration = .zero

    func addresses(of peer: PeerDevice) -> AsyncStream<DeviceAddress> {
        AsyncStream { tell in
            Task {
                for address in found {
                    tell.yield(address)
                    try? await Task.sleep(for: apart)
                }
            }
        }
    }
}

private struct SilentPeer {
    let address: DeviceAddress
    private let endpoint: Endpoint
    private let connection: Task<Connection?, Never>

    static func start() async throws -> SilentPeer {
        let endpoint = try await Endpoint.bind(config: EndpointConfig(secretKey: Randomness.bytes(32), alpn: Data("burrow/1".utf8), relays: [], proxy: nil, direct: true, keepAliveMs: 5_000, idleTimeoutMs: 30_000, congestion: .bbr3, datagramQueue: 64 << 10))
        let address = endpoint.address()
        let connection = Task { await endpoint.accept() }
        return SilentPeer(address: DeviceAddress(endpoint: address.id, relays: address.relays, direct: address.direct), endpoint: endpoint, connection: connection)
    }

    func answered() async { _ = await connection.value }

    func close() async { await endpoint.close() }
}

private struct StalledAddresses: AddressBook {
    var asked: AsyncStream<Void>.Continuation?
    var then: DeviceAddress?
    private let lookups = Lookups()

    init(asked: AsyncStream<Void>.Continuation? = nil, then: DeviceAddress? = nil) {
        self.asked = asked
        self.then = then
    }

    func addresses(of peer: PeerDevice) -> AsyncStream<DeviceAddress> {
        AsyncStream { found in
            Task {
                if let then, await lookups.next() > 1 {
                    found.yield(then)
                    found.finish()
                } else {
                    asked?.yield()
                }
            }
        }
    }
}

private actor Lookups {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

struct OpenDirectory: DeviceDirectory {
    func credential() async -> Data { Data() }

    func admits(_ peer: PeerDevice, signer: VerifyingKey, credential: Data) async -> Bool { true }
}
