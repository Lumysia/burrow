@testable import BurrowCarriers
import BurrowCore
@testable import BurrowSync
import BurrowTestNetwork
import BurrowTestWorld
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(2)))
struct DoorbellTests {
    @Test(arguments: [
        ("https://1.1.1.1/t", true), ("https://[2606:4700:4700::1111]/t", true),
        ("http://1.1.1.1/t", false), ("https://127.0.0.1/t", false), ("https://10.1.2.3/t", false), ("https://172.20.0.1/t", false),
        ("https://192.168.1.1/t", false), ("https://169.254.1.1/t", false), ("https://100.64.0.1/t", false),
        ("https://[::1]/t", false), ("https://[fd00::1]/t", false), ("https://[fe80::1]/t", false), ("https://[::ffff:10.0.0.1]/t", false),
    ])
    func onlyPublicHTTPSIsRung(_ url: String, _ admitted: Bool) async throws {
        #expect(await PushFence.publicHTTPS.admits(try #require(URL(string: url))) == admitted)
    }

    @Test func aHeldMessageRingsTheFriendsDoorbellWithFixedTextAtMostOnceInTenMinutes() async throws {
        let server = try await TestMail.start()
        let sink = HTTPSink()
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, keeping: false, mail: server) }
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        for node in [ana, ben] { try await node.engine.register([note]) }
        try await world.befriend(ana, ben)
        try await until { ana.carriers.mailing?.address != nil && ben.carriers.mailing?.address != nil }
        try await ben.carriers.doorbell.setTarget(sink.url)
        await ana.engine.catchUp()
        try await until { await ana.carriers.knowsDoorbell(of: ben) }

        await ben.setOnline(false)
        try await ana.say("wake up", to: ben)
        #expect(try await eventually { sink.received == [Data(Doorbell.text.utf8)] })
        try await ana.say("and again", to: ben)
        #expect(try await eventually { server.held(for: ben.carriers.mailing?.address ?? "") >= 2 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(sink.received.count == 1)
        sink.stop()
        server.stop()
    }
}
