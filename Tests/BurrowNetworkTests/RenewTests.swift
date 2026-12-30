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
        weak let old = try await ana.network.link(to: ben.local.peer) as AnyObject
        let port = ana.network.localPort
        let known = ana.network.address
        async let next = ana.network.addressChanged(from: known, within: .seconds(20))

        let start = ContinuousClock.now
        await ana.network.renew()
        weak let link = try await ana.network.link(to: ben.local.peer) as AnyObject
        #expect(ContinuousClock.now - start < .seconds(3))
        let isNew = link !== old
        #expect(isNew)
        #expect(ana.network.localPort == port)
        #expect(await next != known)

        await ana.network.renew()
        weak let last = try await ben.network.link(to: ana.local.peer) as AnyObject
        let isNewAgain = last !== link
        #expect(isNewAgain)
        #expect(ana.network.localPort == port)
        for task in drained { task.cancel() }
        await net.stop()
    }

    @Test func whoeverAsksDuringARenewalWaitsForTheNewNetwork() async throws {
        let net = try await TestNetwork.start()
        let ana = try await net.device()
        let old = ana.network.endpoint
        let later = ContinuousClock.now + .seconds(60)
        let answers = await withTaskGroup { group in
            for _ in 0..<2 {
                group.addTask { (await ana.network.renewAfterSleep(now: later), ana.network.endpoint) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(Set(answers.map(\.0)) == [true, false])
        #expect(answers.allSatisfy { $0.1 !== old })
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
