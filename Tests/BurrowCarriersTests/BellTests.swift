@testable import BurrowCarriers
import BurrowChats
@testable import BurrowCore
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Testing

private struct BellModule: ChatHolder {
    static let schemas = ChatModule.schemas + BellBook.schemas

    let chat: ChatModule
    let doorbell: Doorbell
    let courier: Courier
    let membership: PeopleMembership

    init(_ parts: NodeParts) async throws {
        chat = try await ChatModule(parts)
        membership = parts.membership
        doorbell = Doorbell(me: parts.local.peer, engine: parts.engine, store: parts.store, membership: parts.membership, secrets: MemorySecrets(), proxied: false, fence: .anyLocal, now: parts.now)
        courier = Courier(me: parts.local.peer, engine: parts.engine, membership: parts.membership, carriers: [], doorbell: doorbell, grace: .milliseconds(300))
        await parts.engine.project(into: doorbell.bells.book)
    }

    func start() async throws {
        try await chat.start()
        try await courier.start()
    }

    func close() async {
        await courier.close()
        await chat.close()
    }
}

private extension World.Node {
    var bells: BellModule { module as! BellModule }

    func say(_ content: MessageContent, in scope: Scope) async throws -> MessageID {
        try await chat.conversations.send(Draft(content), to: scope)
    }
}

private struct Posted: Decodable {
    let handle: Data
    let bell: Data
}

private struct HoldingCarrier: Carrier {
    let route = CarrierRoute("holding")
    let delay = Duration.zero
    let openings = AsyncStream<Void> { $0.finish() }

    func start(receiving: @escaping ParcelReceiver) async {}
    func carry(_ parcel: SealedParcel, to device: PeerDevice) async -> Handover { .held(.mutualFriend) }
    func collect() async {}
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct BellTests {
    @Test func aMessageTheFriendsDeviceDoesNotHaveRingsItOnceAndOnlyItReadsWhatItSays() async throws {
        let relay = HTTPSink()
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data("ben's phone".utf8)))])
        let reader = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ben.setOnline(false)
        let first = try await ana.say(.text("dinner at eight?"), in: .pair(ben.peer.person))
        try await until { relay.received.count == 1 }
        _ = try await ana.say(.text("bring the good bread"), in: .pair(ben.peer.person))
        try await until { relay.received.count == 2 }
        for reason in [RingReason.unread, .waiting, .call] { await ana.bells.doorbell.ring(ben.peer, for: reason) }
        #expect(relay.received.count == 2)
        let posted = try posted(to: relay)
        #expect(posted.allSatisfy { $0.handle == Data("ben's phone".utf8) && $0.bell.count == BellKey.sealedBytes })
        #expect(posted.map { reader.open($0.bell)?.content } == [.text("dinner at eight?"), .text("bring the good bread")])
        let notice = try #require(reader.open(posted[0].bell))
        #expect(notice.author == ana.peer.person)
        #expect(notice.message == MessageID(scope: .pair(ana.peer.person), author: first.author, sequence: first.sequence))
        relay.stop()
    }

    @Test func aMessageThatArrivedOrWasTakenBackOrIsADayOldRingsNothing() async throws {
        let relay = HTTPSink()
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1])))])
        _ = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        let pair = LogScope(.pair(ben.peer.person), me: ana.peer.person)
        let arrived = try await ana.say(.text("already there"), in: .pair(ben.peer.person))
        try await until { try await ana.engine.holders(of: ana.peer.device, in: pair)[ben.peer.device] ?? 0 >= arrived.sequence }
        await ben.setOnline(false)
        let sorry = try await ana.say(.text("never mind"), in: .pair(ben.peer.person))
        try await ana.chat.conversations.retract(sorry)
        try await Task.sleep(for: .milliseconds(600))
        #expect(relay.received.isEmpty)
        await ana.bells.courier.close()
        _ = try await ana.say(.text("yesterday's news"), in: .pair(ben.peer.person))
        ana.world.advance(days: 1)
        ana.world.advance(seconds: 1)
        await ana.bells.doorbell.ring(ben.peer, for: .unread)
        #expect(relay.received.isEmpty)
        relay.stop()
    }

    @Test func withoutTheKeyOrWithoutTheRelayTheNextWayRingsForWhatACarrierHolds() async throws {
        let (relay, plain) = (HTTPSink(status: 503), HTTPSink())
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1]))), .post(plain.url)])
        await ana.bells.courier.close()
        await ben.setOnline(false)
        _ = try await ana.say(.text("are you up?"), in: .pair(ben.peer.person))
        await ana.bells.doorbell.ring(ben.peer, for: .unread)
        #expect([relay, plain].map(\.received.count) == [0, 0])
        await ana.bells.doorbell.ring(ben.peer, for: .waiting)
        #expect([relay, plain].map(\.received.count) == [0, 1])

        await ben.setOnline(true)
        _ = try await ben.bells.doorbell.bells.reader()
        await ana.engine.catchUp()
        try await hasKey(ana, of: ben)
        await ben.setOnline(false)
        _ = try await ana.say(.text("still there?"), in: .pair(ben.peer.person))
        ana.world.advance(seconds: 700)
        for reason in [RingReason.unread, .waiting] { await ana.bells.doorbell.ring(ben.peer, for: reason) }
        #expect([relay, plain].map(\.received.count) == [1, 2])
        [relay, plain].forEach { $0.stop() }
    }

    @Test func aNewMemberIsNotRungWithWhatWasSaidBefore() async throws {
        let relay = HTTPSink()
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1])))])
        let reader = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ben.setOnline(false)
        let group = try await ana.chat.groups.create(name: "Hikers", members: [])
        _ = try await ana.say(.text("a surprise for Ben"), in: .group(group))
        try await ana.chat.groups.add(ben.peer.person, as: .member, to: group)
        _ = try await ana.say(.text("welcome, Ben"), in: .group(group))
        try await until { relay.received.count == 1 }
        try await Task.sleep(for: .milliseconds(500))
        let notices = try posted(to: relay).map { reader.open($0.bell) }
        #expect(notices.map { $0?.content } == [.text("welcome, Ben")])
        #expect(notices.first??.message.scope == .group(group))
        relay.stop()
    }

    @Test func anEditMadeWhileSomeoneWasOutOfTheGroupIsNotRungToThem() async throws {
        let relay = HTTPSink()
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1])))])
        let reader = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ana.bells.courier.close()
        let group = try await ana.chat.groups.create(name: "Hikers", members: [])
        try await ana.chat.groups.add(ben.peer.person, as: .member, to: group)
        await ben.setOnline(false)
        let kept = try await ana.say(.text("the lake"), in: .group(group)), changed = try await ana.say(.text("at noon"), in: .group(group))
        try await ana.chat.groups.remove(ben.peer.person, from: group)
        for id in [kept, changed] { try await ana.chat.conversations.edit(id, to: .text("a surprise for Ben")) }
        try await ana.chat.groups.add(ben.peer.person, as: .member, to: group)
        ana.world.advance(seconds: 1)
        try await ana.chat.conversations.edit(changed, to: .text("at one"))
        await ana.bells.doorbell.ring(ben.peer, for: .unread)
        #expect(try posted(to: relay).map { reader.open($0.bell)?.content } == [.text("at one")])
        relay.stop()
    }

    @Test func aMessageEditedIntoOneOnlyTheAppReadsRingsNothing() async throws {
        let relay = HTTPSink()
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1])))])
        _ = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ana.bells.courier.close()
        let order = MessageKind<String>("test.order", version: 1, reader: .app, maximumBytes: 1024)
        try await ana.engine.register([order.descriptor])
        await ben.setOnline(false)
        let id = try await ana.say(.text("two teas"), in: .pair(ben.peer.person))
        try await ana.chat.conversations.edit(id, to: .app(order.payload("two teas")))
        await ana.bells.doorbell.ring(ben.peer, for: .unread)
        #expect(relay.received.isEmpty)
        relay.stop()
    }

    @Test(arguments: [false, true]) func everyMessageHasItsOwnTimeToArrive(_ isHeld: Bool) async throws {
        let relay = HTTPSink()
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1])))])
        let reader = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ana.bells.courier.close()
        await ben.setOnline(false)
        let courier = Courier(me: ana.peer, engine: ana.engine, membership: ana.bells.membership, carriers: isHeld ? [HoldingCarrier()] : [], doorbell: ana.bells.doorbell, grace: .seconds(1))
        try await courier.start()
        for (index, text) in ["one", "two"].enumerated() {
            _ = try await ana.say(.text(text), in: .pair(ben.peer.person))
            let sent = ContinuousClock.now
            if index == 0 {
                try await Task.sleep(for: .milliseconds(700))
                #expect(relay.received.isEmpty)
            } else {
                try await until { relay.received.count == 2 }
                #expect(ContinuousClock.now - sent >= .milliseconds(950))
            }
        }
        #expect(try posted(to: relay).map { reader.open($0.bell)?.content } == [.text("one"), .text("two")])
        await courier.close()
        relay.stop()
    }

    @Test func whatACarrierTookEarlyStillRingsAnotherWayWhenTheRelayFails() async throws {
        let (relay, plain) = (HTTPSink(status: 503), HTTPSink())
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1]))), .post(plain.url)])
        _ = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ana.bells.courier.close()
        await ben.setOnline(false)
        let courier = Courier(me: ana.peer, engine: ana.engine, membership: ana.bells.membership, carriers: [HoldingCarrier()], doorbell: ana.bells.doorbell, grace: .seconds(1))
        try await courier.start()
        _ = try await ana.say(.text("anyone home?"), in: .pair(ben.peer.person))
        try await Task.sleep(for: .milliseconds(600))
        #expect([relay, plain].map(\.received.count) == [0, 0])
        try await until { plain.received.count == 1 }
        #expect(relay.received.count == 1)
        await courier.close()
        [relay, plain].forEach { $0.stop() }
    }

    @Test func aHandleTheRelayCallsGoneIsNotTriedAgainUntilThereIsAnother() async throws {
        let (relay, plain) = (HTTPSink(status: 410), HTTPSink())
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1]))), .post(plain.url)])
        _ = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ana.bells.courier.close()
        await ben.setOnline(false)
        for number in 1...2 {
            _ = try await ana.say(.text("\(number)"), in: .pair(ben.peer.person))
            await ana.bells.doorbell.ring(ben.peer, for: .waiting)
            #expect([relay, plain].map(\.received.count) == [1, number])
            ana.world.advance(seconds: 700)
        }
        await ana.bells.doorbell.ring(ben.peer, for: .unread)
        #expect(relay.received.count == 1)

        await ben.setOnline(true)
        let old = await ana.bells.membership.record(PushTarget.kind, of: ben.peer)
        try await ben.bells.doorbell.set([.relay(RelayBell(url: relay.url, handle: Data([2])))])
        await ana.engine.catchUp()
        try await until { await ana.bells.membership.record(PushTarget.kind, of: ben.peer) != old }
        await ben.setOnline(false)
        _ = try await ana.say(.text("3"), in: .pair(ben.peer.person))
        await ana.bells.doorbell.ring(ben.peer, for: .unread)
        #expect(try posted(to: relay).map(\.handle) == [Data([1]), Data([2])])
        [relay, plain].forEach { $0.stop() }
    }

    @Test func whatACarrierHoldsWithoutAMessageToRingForRingsNoWay() async throws {
        let (relay, plain) = (HTTPSink(), HTTPSink())
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1]))), .post(plain.url)])
        _ = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ana.bells.courier.close()
        await ben.setOnline(false)
        await ana.bells.doorbell.ring(ben.peer, for: .waiting)
        #expect([relay, plain].map(\.received.count) == [0, 0])
        _ = try await ana.say(.text("now there is one"), in: .pair(ben.peer.person))
        for _ in 0..<2 { await ana.bells.doorbell.ring(ben.peer, for: .waiting) }
        #expect([relay, plain].map(\.received.count) == [1, 0])
        [relay, plain].forEach { $0.stop() }
    }

    @Test func manyWaitingMessagesRingWithTheNewestAndACallComesFirst() async throws {
        let relay = HTTPSink()
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1])))])
        let reader = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ana.bells.courier.close()
        await ben.setOnline(false)
        for number in 1...12 { _ = try await ana.say(.text("\(number)"), in: .pair(ben.peer.person)) }
        for _ in 0..<2 { await ana.bells.doorbell.ring(ben.peer, for: .call) }
        #expect(try posted(to: relay).map { reader.open($0.bell)?.content } == (5...12).reversed().map { .text("\($0)") })
        relay.stop()
    }

    @Test func leavingTheAppRingsAtOnce() async throws {
        let relay = HTTPSink()
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1])))])
        _ = try await ben.bells.doorbell.bells.reader()
        try await hasKey(ana, of: ben)
        await ana.bells.courier.close()
        await ben.setOnline(false)
        _ = try await ana.say(.text("off to the train"), in: .pair(ben.peer.person))
        await ana.bells.courier.handOver()
        #expect(relay.received.count == 1)
        relay.stop()
    }

    @Test func theSecretIsRenewedAfterAMonthAndOlderBellsStillOpen() async throws {
        let relay = HTTPSink()
        let (ana, ben) = try await friends([.relay(RelayBell(url: relay.url, handle: Data([1])))])
        let bells = ben.bells.doorbell.bells
        let first = try await bells.reader()
        try await hasKey(ana, of: ben)
        let old = await ana.bells.doorbell.bells.key(for: ben.peer)
        #expect(try await bells.reader() == first)
        ben.world.advance(days: 31)
        let second = try await bells.reader()
        #expect(second.secrets.count == 2 && second.secrets.last == first.secrets.first)
        await ana.engine.catchUp()
        try await until { await ana.bells.doorbell.bells.key(for: ben.peer) != old }
        for _ in 0..<3 {
            ben.world.advance(days: 31)
            #expect(try await bells.reader().secrets.count <= Bells.secretsKept)
        }
        relay.stop()
    }

    private func posted(to relay: HTTPSink) throws -> [Posted] {
        try relay.received.map { try JSONDecoder().decode(Posted.self, from: $0) }
    }

    private func hasKey(_ ana: World.Node, of ben: World.Node) async throws {
        try await until { await ana.bells.doorbell.bells.key(for: ben.peer) != nil }
    }

    private func friends(_ bells: [Bell]) async throws -> (World.Node, World.Node) {
        let world = World(schemas: BellModule.schemas) { try await BellModule($0) }
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        try await ben.bells.doorbell.set(bells)
        await ana.engine.catchUp()
        try await until { await ana.bells.membership.record(PushTarget.kind, of: ben.peer)?.isEmpty == false }
        return (ana, ben)
    }
}
