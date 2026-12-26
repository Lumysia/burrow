import BurrowCore
@testable import BurrowNetwork
import BurrowShim
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct NearbyTests {
    @Test func devicesLinkThroughALoopbackRouteAloneWithNoRelay() async throws {
        let alice = try await bareDevice()
        let port = try #require(alice.localPort)
        let hop = try #require(LoopbackHop(to: port, answers: true))
        let route = try #require(LoopbackHop(to: hop.port, answers: true))
        let bob = try await bareDevice(knowing: DeviceAddress(endpoint: alice.address.endpoint, relays: [], direct: ["127.0.0.1:\(route.port)"]))
        try await talk(from: bob, to: alice)
        await alice.close()
        await bob.close()
        hop.stop()
        route.stop()
    }

    @Test func aDeviceThatLostItsNetworksLeavesTheLinksThatWentOverThem() async throws {
        let alice = try await bareDevice()
        let bob = try await bareDevice(knowing: alice.address)
        let left = try await bob.link(to: alice.device.peer)
        await bob.leaveLostLinks()
        #expect(try await bob.link(to: alice.device.peer) as AnyObject !== left as AnyObject)
        await alice.close()
        await bob.close()
    }

    @Test func onlyALinkWithALoopbackPathOutlivesTheNetworks() {
        func path(_ address: String, relay: String? = nil) -> PathInfo { PathInfo(relay: relay, address: address, selected: true, rttMicros: 1) }
        #expect(IrohLink.isCarriedNearby([path("Ip(192.0.2.4:7000)"), path("Ip(127.0.0.1:40092)")]))
        #expect(!IrohLink.isCarriedNearby([path("Ip(192.0.2.4:7000)")]))
        #expect(!IrohLink.isCarriedNearby([path("Relay(http://127.0.0.1/)", relay: "http://127.0.0.1/")]))
    }

    #if canImport(Network)
    @Test func aDeviceSeenNearbyIsLinkedThroughTheSystemsConnectionsAlone() async throws {
        let alice = try await bareDevice()
        let (hers, his) = (BonjourNetwork(followsNetworks: false), BonjourNetwork(followsNetworks: false))
        let name = Base32.encode(Randomness.bytes(32))
        var sightings = await his.sightings().filter { $0.isEmpty || $0.contains { $0.name == name } }.makeAsyncIterator()
        func seen(_ value: Data?) async {
            while let entries = await sightings.next(), entries.first(where: { $0.name == name })?.value != value {}
        }
        await hers.announce([LocalEntry(name: name, value: Randomness.bytes(960))], answeringAt: alice.localPort)
        await his.look(peerToPeer: true)
        let changed = Randomness.bytes(960)
        await hers.announce([LocalEntry(name: name, value: changed)], answeringAt: alice.localPort)
        await seen(changed)
        let way = try #require(await his.route(to: name))
        let bob = try await bareDevice(knowing: DeviceAddress(endpoint: alice.address.endpoint, relays: [], direct: [way]))
        try await talk(from: bob, to: alice)
        let again = Randomness.bytes(960)
        await hers.announce([LocalEntry(name: name, value: again)], answeringAt: alice.localPort)
        await seen(again)
        await his.look(peerToPeer: false)
        #expect(await his.route(to: name) == nil)
        await hers.stop()
        await seen(nil)
        await his.stop()
        await alice.close()
        await bob.close()
    }

    @Test func anAnnouncedValueComesBackWholeFromItsTextRecord() {
        let value = Data((0..<960).map { UInt8(truncatingIfNeeded: $0) })
        #expect(BonjourNetwork.value(BonjourNetwork.record(value)) == value)
    }
    #endif

    private func talk(from bob: IrohNetwork, to alice: IrohNetwork) async throws {
        let name = ChannelName("test")
        let link = try await bob.link(to: alice.device.peer)
        var links = alice.links.makeAsyncIterator()
        let answering = try #require(await links.next())
        let channel = try await link.open(name)
        try await channel.send(Data(repeating: 7, count: 200_000))
        var incoming = answering.incoming.makeAsyncIterator()
        let arrived = try #require(await incoming.next())
        var messages = arrived.messages.makeAsyncIterator()
        #expect(try await messages.next()?.count == 200_000)
    }

    private func bareDevice(knowing address: DeviceAddress? = nil) async throws -> IrohNetwork {
        let local = LocalDevice(peer: PeerDevice(person: .random(), device: .random()), signer: .generate())
        return try await IrohNetwork.start(device: local, directory: OpenDirectory(), addresses: OneAddress(address: address), settings: EndpointSettings(relays: []))
    }
}

private struct OneAddress: AddressBook {
    let address: DeviceAddress?

    func addresses(of peer: PeerDevice) -> AsyncStream<DeviceAddress> {
        AsyncStream { found in
            if let address { found.yield(address) }
            found.finish()
        }
    }
}
