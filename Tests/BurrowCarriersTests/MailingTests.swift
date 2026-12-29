@testable import BurrowCarriers
import BurrowCore
import BurrowNetwork
@testable import BurrowSync
import BurrowTestNetwork
import BurrowTestWorld
import Foundation
import GRDB
import Synchronization
import Testing

@Suite(.serialized, .timeLimit(.minutes(2)))
struct MailingTests {
    func pair(_ world: World) async throws -> (World.Node, World.Node) {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        for node in [ana, ben] { try await node.engine.register([note]) }
        try await world.befriend(ana, ben)
        try await until { await ana.knows(mailOf: ben) }
        try await until { await ben.knows(mailOf: ana) }
        return (ana, ben)
    }

    @Test func aFriendWithNobodyInCommonGetsWhatTheyMissedByMail() async throws {
        let server = try await TestMail.start()
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, keeping: false, mail: server) }
        let (ana, ben) = try await pair(world)
        let benAddress = try #require(ben.carriers.mailing?.address)
        await ben.setOnline(false)
        let before = await ben.heard(from: ana)
        try await ana.say("by mail", to: ben)
        let pair = LogScope(.pair(ben.peer.person), me: ana.peer.person)
        #expect(try await eventually { server.held(for: benAddress) > 0 })
        #expect(try await eventually { await ana.heldMarks()[HeldMark(scope: pair, author: ana.peer.device, heldBy: .mail)] != nil })

        await ana.setOnline(false)
        await ben.setOnline(true)
        await ben.carriers.courier.catchUp()
        #expect(await ben.heard(from: ana) > before)
        #expect(server.held(for: benAddress) == 0)
        server.stop()
    }

    @Test func mailWaitsOnTheServerWhileTheStoreIsFull() async throws {
        let server = try await TestMail.start()
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, keeping: false, mail: server) }
        let (ana, ben) = try await pair(world)
        let address = try #require(ben.carriers.mailing?.address)
        await ben.setOnline(false)
        let before = await ben.heard(from: ana)
        try await ana.say(String(repeating: "x", count: 60 * 1024), to: ben)
        #expect(try await eventually { server.held(for: address) > 0 })
        await ana.setOnline(false)
        await ben.setOnline(true)
        try await ben.limitPages(1)
        await ben.carriers.courier.catchUp()
        #expect(server.held(for: address) > 0)
        try await ben.limitPages(1_000_000)
        await ben.carriers.courier.catchUp()
        #expect(await ben.heard(from: ana) > before)
        #expect(server.held(for: address) == 0)
        server.stop()
    }

    @Test func anAccountStaysUntilItsReplacementExists() async throws {
        let server = try await TestMail.start()
        let isRefusing = Mutex(false)
        let world = World(schemas: [KeptParcels.schema]) { parts in
            Carriers(parts, keeping: false, mail: server) { _ throws(MailError) in
                if isRefusing.withLock({ $0 }) { throw .unreachable }
            }
        }
        let (ana, ben) = try await pair(world)
        let mailing = try #require(ben.carriers.mailing)
        let address = try #require(mailing.address)
        isRefusing.withLock { $0 = true }
        await #expect(throws: BurrowError.unreachable) { try await mailing.replaceAccount() }
        #expect(mailing.address == address)
        #expect(await ana.knownMail(of: ben) == address)
        isRefusing.withLock { $0 = false }
        #expect(try await mailing.replaceAccount() != address)
        server.stop()
    }

    @Test func aFirstStartOfflineGetsItsMailboxOnceTheNetworkIsBack() async throws {
        let server = try await TestMail.start()
        let isOffline = Mutex(true)
        let world = World(schemas: [KeptParcels.schema]) { parts in
            Carriers(parts, keeping: false, mail: server) { _ throws(MailError) in
                if isOffline.withLock({ $0 }) { throw .unreachable }
            }
        }
        let ana = try await world.person(named: "Ana")
        try await Task.sleep(for: .milliseconds(300))
        let mailing = try #require(ana.carriers.mailing)
        #expect(mailing.address == nil)
        isOffline.withLock { $0 = false }
        await ana.carriers.courier.catchUp()
        #expect(try await eventually(.seconds(3)) { mailing.address != nil })
        server.stop()
    }

    @Test func handingOverMailsAtOnce() async throws {
        let server = try await TestMail.start()
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, delay: .seconds(600), keeping: false, mail: server) }
        let (ana, ben) = try await pair(world)
        let address = try #require(ben.carriers.mailing?.address)
        await ben.setOnline(false)
        try await ana.say("before the lift doors close", to: ben)
        #expect(server.held(for: address) == 0)
        await ana.carriers.courier.handOver()
        #expect(server.held(for: address) == 1)
        server.stop()
    }

    @Test func handingOverWithoutAMailboxMakesOneFirst() async throws {
        let server = try await TestMail.start()
        let isOffline = Mutex(true)
        let world = World(schemas: [KeptParcels.schema]) { parts in
            Carriers(parts, delay: .seconds(600), keeping: false, mail: server) { _ throws(MailError) in
                if isOffline.withLock({ $0 }) { throw .unreachable }
            }
        }
        let ana = try await world.person(named: "Ana")
        try await Task.sleep(for: .milliseconds(200))
        isOffline.withLock { $0 = false }
        let ben = try await world.person(named: "Ben")
        for node in [ana, ben] { try await node.engine.register([note]) }
        try await world.befriend(ana, ben)
        try await until { await ana.knows(mailOf: ben) }
        #expect(ana.carriers.mailing?.address == nil)
        let address = try #require(ben.carriers.mailing?.address)
        await ben.setOnline(false)
        try await ana.say("before the lift doors close", to: ben)
        await ana.carriers.courier.handOver()
        #expect(server.held(for: address) > 0)
        server.stop()
    }

    @Test func aMailboxThatArrivesAfterClosingIsNotKept() async throws {
        let server = try await TestMail.start()
        let (isAsked, asked) = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        let world = World(schemas: [KeptParcels.schema]) { parts in
            Carriers(parts, keeping: false, mail: server) { _ in
                asked.finish()
                _ = gate.wait(timeout: .now() + 10)
            }
        }
        let ana = try await world.person(named: "Ana")
        for await _ in isAsked {}
        let mailing = try #require(ana.carriers.mailing)
        mailing.close()
        gate.signal()
        try await Task.sleep(for: .milliseconds(300))
        #expect(mailing.address == nil)
        server.stop()
    }

    @Test func anAccountIsMadeOnAnotherServerWhenOneIsDown() async throws {
        let up = MailLogin(address: "ana@b.example", login: "ana", password: "x", imap: MailHost(host: "b.example", port: 993, security: .tls), smtp: MailHost(host: "b.example", port: 465, security: .tls))
        let asked = Mutex<[String]>([])
        for _ in 0..<20 {
            let login = try await Mailing.account(onOneOf: ["a.example", "b.example", "c.example"]) { relay throws(MailError) in
                asked.withLock { $0.append(relay) }
                guard relay == "b.example" else { throw .unreachable }
                return up
            }
            #expect(login == up)
        }
        #expect(Set(asked.withLock { $0 }) == ["a.example", "b.example", "c.example"])
    }

    @Test func mailThatDoesNotOpenIsDeletedUnread() async throws {
        let server = try await TestMail.start()
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, keeping: false, mail: server) }
        let (_, ben) = try await pair(world)
        let address = try #require(ben.carriers.mailing?.address)
        server.deliver(Data("not for us".utf8), to: address)
        #expect(server.held(for: address) == 1)
        await ben.carriers.courier.catchUp()
        #expect(server.held(for: address) == 0)
        server.stop()
    }

    @Test func turningMailOffWithdrawsTheAddressAndAReplacedAccountIsToldAgain() async throws {
        let server = try await TestMail.start()
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, keeping: false, mail: server) }
        let (ana, ben) = try await pair(world)
        await ana.engine.catchUp()
        let mailing = try #require(ben.carriers.mailing)
        #expect(try await eventually { await ana.knownMail(of: ben) == mailing.address })
        try await mailing.setEnabled(false)
        #expect(mailing.address == nil)
        #expect(try await eventually { await ana.knownMail(of: ben) == nil })
        try await mailing.setEnabled(true)
        let replaced = try await mailing.replaceAccount()
        #expect(try await eventually { await ana.knownMail(of: ben) == replaced })
        server.stop()
    }
}

extension World.Node {
    func limitPages(_ count: Int) async throws {
        try await engine.database { db in _ = try Int.fetchOne(db, sql: "PRAGMA max_page_count = \(count)") }
    }

    func knows(mailOf other: World.Node) async -> Bool {
        guard let address = other.carriers.mailing?.address else { return false }
        return await knownMail(of: other) == address
    }

    func knownMail(of other: World.Node) async -> String? {
        let scope = LogScope(.pair(other.peer.person), me: peer.person)
        guard case .perDevice(let values) = try? await engine.records(of: MailAddress.kind.name, rule: .perDevice, in: scope, of: other.peer.person),
              let bytes = values[other.peer.device], !bytes.isEmpty
        else { return nil }
        return (try? Wire.decode(MailAddress.self, from: bytes, limit: 1024))?.address
    }
}
