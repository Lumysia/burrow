@testable import BurrowCarriers
@testable import BurrowCore
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(2)))
struct OwnRingerTests {
    let sink = HTTPSink()

    @Test func onlyOwnDevicesHoldTheAddressAndRingIt() async throws {
        let (mac, phone, ben) = try await setUp()
        #expect(await ben.bells.membership.record(PushTarget.kind, of: phone.peer)?.isEmpty != false)
        #expect(await ben.bells.membership.record(PushTarget.ownKind, of: phone.peer) == nil)
        for reason in [RingReason.waiting, .call] {
            await ben.bells.doorbell.ring(phone.peer, for: reason)
            await mac.bells.doorbell.ring(phone.peer, for: reason)
        }
        await ben.bells.ownRinger.ring(for: .call)
        #expect(sink.received.isEmpty)
        await mac.bells.ownRinger.ring(for: .call)
        #expect(sink.received == [Data(Doorbell.text.utf8)])

        try await phone.bells.doorbell.set([.post(sink.url)])
        try await until { await ben.bells.membership.record(PushTarget.kind, of: phone.peer)?.isEmpty == false }
        try await until { await mac.bells.membership.record(PushTarget.ownKind, of: phone.peer)?.isEmpty == true }
        await mac.bells.ownRinger.ring(for: .call)
        #expect(sink.received.count == 1)
        sink.stop()
    }

    @Test func aChatRingsOnceUntilItIsReadAndIsRemindedOfOnce() async throws {
        let (mac, phone, ben) = try await setUp()
        let time = mac.bells.time
        await phone.setOnline(false)
        time.hold()
        try await tell(mac, "dinner at eight?", from: ben)
        time.advance(milliseconds: 4999)
        #expect(sink.received.isEmpty)
        time.advance(milliseconds: 1)
        try await until { sink.received.count == 1 && time.sleepers > 0 }
        try await tell(mac, "bring bread", from: ben)
        time.advance(milliseconds: 599_999)
        #expect(sink.received.count == 1)
        time.advance(milliseconds: 1)
        try await until { sink.received.count == 2 }
        try await tell(mac, "and wine", from: ben)
        time.advance(milliseconds: 3_600_000)
        try await Task.sleep(for: .milliseconds(200))
        #expect(sink.received.count == 2)

        try await mac.chat.conversations.markRead(in: .pair(ben.peer.person))
        try await tell(mac, "never mind", from: ben)
        time.advance(milliseconds: 5000)
        try await until { sink.received.count == 3 }
        sink.stop()
    }

    @Test func whatThePhoneHasOrWasReadDoesNotRing() async throws {
        let (mac, phone, ben) = try await setUp()
        let time = mac.bells.time
        time.hold()
        let here = try await tell(mac, "on both", from: ben)
        try await until { try await holds(phone, here, seenBy: mac) }
        time.advance(milliseconds: 5000)
        await phone.setOnline(false)
        try await tell(mac, "read on the Mac", from: ben)
        try await mac.chat.conversations.markRead(in: .pair(ben.peer.person))
        time.advance(milliseconds: 5000)
        try await Task.sleep(for: .milliseconds(200))
        #expect(sink.received.isEmpty)
        sink.stop()
    }

    @Test func newsRingsOnceAfterTheGraceAndAFailedRingIsTriedAgain() async throws {
        let refusing = HTTPSink(status: 503)
        let (mac, phone, _) = try await setUp()
        let time = mac.bells.time
        time.hold()
        for _ in 0..<2 { await mac.bells.ownRinger.ring(for: .news) }
        time.advance(milliseconds: 5000)
        try await until { sink.received.count == 1 }
        time.advance(milliseconds: 3_600_000)
        #expect(time.sleepers == 0)

        let before = await mac.bells.membership.record(PushTarget.ownKind, of: phone.peer)
        try await phone.bells.doorbell.set([.post(refusing.url)], heldBy: .ownDevices)
        try await until { await mac.bells.membership.record(PushTarget.ownKind, of: phone.peer) != before }
        await mac.bells.ownRinger.ring(for: .news)
        time.advance(milliseconds: 5000)
        try await until { refusing.received.count == 1 && time.sleepers == 1 }
        time.advance(milliseconds: 60_000)
        try await until { refusing.received.count == 2 && time.sleepers == 1 }
        time.advance(milliseconds: 24 * 3_600_000)
        try await until { refusing.received.count == 3 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(time.sleepers == 0)
        for sink in [sink, refusing] { sink.stop() }
    }

    @Test func aRelayBellNeedsFriendsToHoldIt() async throws {
        let (_, phone, _) = try await setUp()
        await #expect(throws: BurrowError.invalid) {
            try await phone.bells.doorbell.set([.relay(RelayBell(url: sink.url, handle: Data([1])))], heldBy: .ownDevices)
        }
        sink.stop()
    }

    @discardableResult
    private func tell(_ mac: World.Node, _ text: String, from ben: World.Node) async throws -> MessageID {
        let sent = try await ben.say(.text(text), in: .pair(mac.peer.person))
        let id = MessageID(scope: .pair(ben.peer.person), author: sent.author, sequence: sent.sequence)
        try await until { try await mac.chat.messages(id.scope).contains { $0.id == id } }
        await mac.bells.ownRinger.ring(for: .message(id))
        return id
    }

    private func holds(_ phone: World.Node, _ id: MessageID, seenBy mac: World.Node) async throws -> Bool {
        try await mac.engine.holders(of: id.author, in: LogScope(id.scope, me: mac.peer.person))[phone.peer.device] ?? 0 >= id.sequence
    }

    private func setUp() async throws -> (mac: World.Node, phone: World.Node, ben: World.Node) {
        let world = World(schemas: BellModule.schemas) { try await BellModule($0) }
        let mac = try await world.person(named: "Ana")
        let phone = try await world.device(of: mac)
        let ben = try await world.person(named: "Ben")
        try await world.befriend(mac, ben)
        try await phone.bells.doorbell.set([.post(sink.url)], heldBy: .ownDevices)
        try await until { await mac.bells.membership.record(PushTarget.ownKind, of: phone.peer)?.isEmpty == false }
        return (mac, phone, ben)
    }
}
