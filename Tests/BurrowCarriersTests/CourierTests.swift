@testable import BurrowCarriers
import BurrowCore
import BurrowNetwork
@testable import BurrowSync
import BurrowTestNetwork
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

final class FickleCarrier: Carrier {
    let route = CarrierRoute("fickle")
    let delay: Duration
    let openings = AsyncStream<Void> { _ in }
    private let state = Mutex((isTaking: false, offered: 0, taken: 0))

    init(delay: Duration) { self.delay = delay }

    var offered: Int { state.withLock { $0.offered } }
    var taken: Int { state.withLock { $0.taken } }

    func setTaking(_ taking: Bool) { state.withLock { $0.isTaking = taking } }

    func start(receiving: @escaping ParcelReceiver) async {}

    func carry(_ parcel: SealedParcel, to device: PeerDevice) async -> Handover {
        state.withLock { state in
            state.offered += 1
            guard state.isTaking else { return .notTaken }
            state.taken += 1
            return .held(.mail)
        }
    }

    func collect() async {}
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct CourierTests {
    func pair(delay: Duration) async throws -> (World.Node, World.Node, FickleCarrier) {
        let carrier = FickleCarrier(delay: delay)
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, keeping: false, other: carrier) }
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        for node in [ana, ben] { try await node.engine.register([note]) }
        try await world.befriend(ana, ben)
        try await until { await ana.engine.membership.sealingKey(of: ben.peer) != nil }
        await ben.setOnline(false)
        return (ana, ben, carrier)
    }

    @Test func whatACarrierRefusedIsOfferedAgainOnCatchUp() async throws {
        let (ana, ben, carrier) = try await pair(delay: .milliseconds(50))
        try await ana.say("in a tunnel", to: ben)
        try await until { carrier.offered > 0 }
        try await Task.sleep(for: .milliseconds(300))
        carrier.setTaking(true)
        #expect(carrier.taken == 0)
        await ana.carriers.courier.catchUp()
        #expect(try await eventually(.seconds(3)) { carrier.taken > 0 })
    }

    @Test func handingOverDoesNotWaitForTheDelay() async throws {
        let (ana, ben, carrier) = try await pair(delay: .seconds(600))
        carrier.setTaking(true)
        try await ana.say("on my way out", to: ben)
        await ana.carriers.courier.handOver()
        #expect(carrier.taken == 1)
        await ana.carriers.courier.handOver()
        #expect(carrier.taken == 1)
    }

    @Test func handingOverLeavesWhatWasRefusedOrAlreadyWaitedAtTheStart() async throws {
        let (ana, ben, carrier) = try await pair(delay: .milliseconds(20))
        try await ana.say("nobody takes this", to: ben)
        try await until { carrier.offered > 0 }
        try await Task.sleep(for: .milliseconds(200))
        let offered = carrier.offered
        await ana.carriers.courier.handOver()
        #expect(carrier.offered == offered)

        let later = FickleCarrier(delay: .seconds(600))
        later.setTaking(true)
        let courier = Courier(me: ana.peer, engine: ana.engine, membership: ana.carriers.membership, carriers: [later])
        try await courier.start()
        await courier.handOver()
        #expect(later.offered == 0)
        try await ana.say("this is new", to: ben)
        await courier.handOver()
        #expect(later.taken == 1)
        await courier.close()
    }

    @Test func handingOverTwiceAtOnceSendsNothingTwice() async throws {
        let (ana, ben, carrier) = try await pair(delay: .seconds(600))
        carrier.setTaking(true)
        try await ana.say("once", to: ben)
        let courier = ana.carriers.courier
        await withTaskGroup { group in
            for _ in 0..<8 { group.addTask { await courier.handOver() } }
        }
        #expect(carrier.taken == 1)
    }
}
