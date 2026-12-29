import BurrowCore
@testable import BurrowNetwork
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(1)))
struct RenewTests {
    @Test func aDeviceStartsItsNetworkAgainOnTheSamePortAndLinksAtOnce() async throws {
        let net = try await TestNetwork.start()
        let ana = try await net.device()
        let ben = try await net.device()
        let drained = [ana, ben].map { device in Task { for await _ in device.network.links {} } }
        let old = ObjectIdentifier(try await ana.network.link(to: ben.local.peer) as AnyObject)
        let port = ana.network.localPort
        let known = ana.network.address
        async let next = ana.network.addressChanged(from: known, within: .seconds(20))

        let start = ContinuousClock.now
        await ana.network.renew()
        let link = ObjectIdentifier(try await ana.network.link(to: ben.local.peer) as AnyObject)
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(link != old)
        #expect(ana.network.localPort == port)
        #expect(await next != known)

        await ana.network.renew()
        #expect(ObjectIdentifier(try await ben.network.link(to: ana.local.peer) as AnyObject) != link)
        #expect(ana.network.localPort == port)
        for task in drained { task.cancel() }
        await net.stop()
    }

    @Test func aDialUnderWayGoesOnOverTheNewNetwork() async throws {
        let net = try await TestNetwork.start()
        let ana = try await net.device()
        let ben = try await net.device()
        async let link = ana.network.link(to: ben.local.peer)
        await ana.network.renew()
        #expect(try await link.peer == ben.local.peer)
        await net.stop()
    }
}
