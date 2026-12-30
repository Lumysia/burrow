@testable import BurrowCarriers
@testable import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestNetwork
import Crypto
import BurrowTestWorld
import Foundation
import Synchronization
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
        try await ben.carriers.doorbell.set([.post(sink.url)])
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

    @Test func aCallRingsWithinTheQuietTimeAndWhatFollowsItStaysQuiet() async throws {
        let sink = HTTPSink()
        let (ana, ben) = try await friends(targets: [PushTarget.post(url: sink.url.absoluteString)])
        for reason in [RingReason.waiting, .waiting, .call, .waiting, .call] {
            await ana.carriers.doorbell.ring(ben.peer, for: reason)
        }
        #expect(sink.received == Array(repeating: Data(Doorbell.text.utf8), count: 3))
        sink.stop()
    }

    @Test func targetsAreTriedInOrderUntilOneTakesTheRing() async throws {
        let (refusing, first, second) = (HTTPSink(status: 503), HTTPSink(), HTTPSink())
        let targets = [PushTarget.unknown(way: "a way from the future")] + [refusing, first, second].map { PushTarget.post(url: $0.url.absoluteString) }
        let (ana, ben) = try await friends(targets: targets)
        await ana.carriers.doorbell.ring(ben.peer)
        #expect([refusing, first, second].map(\.received.count) == [1, 1, 0])
        for sink in [refusing, first, second] { sink.stop() }
    }

    @Test func relayOnlyRingsAFriendOnlyThroughHostsTheAppKnows() async throws {
        let (theirs, known) = (HTTPSink(), HTTPSink())
        let knownURL = try #require(URL(string: known.url.absoluteString.replacing("127.0.0.1", with: "localhost")))
        let (ana, ben) = try await friends(targets: [theirs.url, knownURL].map { PushTarget.post(url: $0.absoluteString) })
        ana.carriers.doorbell.set(relayOnly: true)
        await ana.carriers.doorbell.ring(ben.peer, for: .call)
        #expect([theirs, known].map(\.received.count) == [0, 1])
        ana.carriers.doorbell.set(relayOnly: false)
        await ana.carriers.doorbell.ring(ben.peer, for: .call)
        #expect([theirs, known].map(\.received.count) == [1, 1])
        for sink in [theirs, known] { sink.stop() }
    }

    @Test func aRingNobodyTookIsTriedAgainAfterAMinuteThenTwoAndACallAtOnce() async throws {
        let sink = HTTPSink(status: 503)
        let (ana, ben) = try await friends(targets: [PushTarget.post(url: sink.url.absoluteString)])
        var counts: [Int] = []
        for wait in [0, 59, 1, 61, 59] {
            ana.world.advance(seconds: UInt64(wait))
            await ana.carriers.doorbell.ring(ben.peer)
            counts.append(sink.received.count)
        }
        #expect(counts == [1, 1, 2, 2, 3])
        await ana.carriers.doorbell.ring(ben.peer, for: .call)
        #expect(sink.received.count == 4)
        sink.stop()
    }

    @Test func aMessageAndACallThatBothFailAtOnceDoNotStartTheQuietTime() async throws {
        let sink = HTTPSink(status: 503, manner: .late)
        let (ana, ben) = try await friends(targets: [PushTarget.post(url: sink.url.absoluteString)])
        async let message: Duration? = ana.carriers.doorbell.ring(ben.peer)
        try await until { sink.received.count == 1 }
        ana.world.advance(seconds: 1)
        await ana.carriers.doorbell.ring(ben.peer, for: .call)
        _ = await message
        ana.world.advance(seconds: 121)
        await ana.carriers.doorbell.ring(ben.peer)
        #expect(sink.received.count == 3)
        sink.stop()
    }

    @Test func aWayThatHoldsSomethingElseThanAnAddressIsSkipped() async throws {
        struct Newer: Encodable {
            let way = "seal"
            let handle = Data(repeating: 7, count: 1300)
        }
        struct Mixed: Encodable {
            let url: String
            func encode(to encoder: any Encoder) throws {
                var list = encoder.unkeyedContainer()
                for _ in 0..<2 { try list.encode(Newer()) }
                try list.encode(PushTarget.post(url: url))
            }
        }
        let sink = HTTPSink()
        let (ana, ben) = try await friends(record: Wire.encode(Mixed(url: sink.url.absoluteString)))
        await ana.carriers.doorbell.ring(ben.peer)
        #expect(sink.received.count == 1)
        sink.stop()
    }

    @Test func aFriendNoMoreIsNotRungEvenWithAnAddressPutInASharedGroup() async throws {
        let sink = HTTPSink()
        let record = try Wire.encode([PushTarget.post(url: sink.url.absoluteString)])
        let (ana, ben) = try await friends(record: record)
        let group = try GroupID(bytes: Data(repeating: 9, count: 32))
        ana.carriers.membership.roster.attach(SharedGroup(group: group, people: [ana.peer.person, ben.peer.person]))
        let slot = RecordSlot(kind: PushTarget.kind.name, rule: .perDevice, scope: .roster(group), person: ben.peer.person)
        try await ana.engine.database { db in
            try Records.apply(.setOwn(record), at: Placement(dot: Dot(device: ben.peer.device, sequence: 1), time: HybridTime(milliseconds: 1, counter: 0, device: ben.peer.device), isCopy: false), in: slot, by: nil, db)
        }
        try await ana.circle.setBlocked(true, ben.peer.person)
        for reason in [RingReason.waiting, .call] { await ana.carriers.doorbell.ring(ben.peer, for: reason) }
        #expect(sink.received.isEmpty)
        #expect(await ana.carriers.membership.record(PeopleKinds.receivingKey, of: ben.peer) == nil)
        sink.stop()
    }

    @Test func aRingCarriesNothingFromTheOneBefore() async throws {
        let sink = HTTPSink(status: 503)
        let (ana, ben) = try await friends(targets: [PushTarget.post(url: sink.url.absoluteString)])
        for _ in 0..<2 { await ana.carriers.doorbell.ring(ben.peer, for: .call) }
        #expect(sink.heads.count == 2)
        #expect(sink.heads.allSatisfy { !$0.lowercased().contains("cookie:") })
        sink.stop()
    }

    @Test func aRingIsTakenOnceTheStatusIsThereHoweverMuchFollows() async throws {
        let sink = HTTPSink(manner: .endless)
        let (ana, ben) = try await friends(targets: [PushTarget.post(url: sink.url.absoluteString)])
        let start = ContinuousClock.now
        await ana.carriers.doorbell.ring(ben.peer)
        #expect(ContinuousClock.now - start < .seconds(5))
        await ana.carriers.doorbell.ring(ben.peer)
        #expect(sink.received.count == 1)
        sink.stop()
    }

    @Test func aPushServerThatStaysSilentHoldsUpNoParcel() async throws {
        let sink = HTTPSink(manner: .silent)
        let (ana, ben) = try await friends(targets: [PushTarget.post(url: sink.url.absoluteString)])
        let carrier = CountingCarrier()
        let courier = Courier(me: ana.peer, engine: ana.engine, membership: ana.carriers.membership, carriers: [carrier], doorbell: ana.carriers.doorbell)
        await ben.setOnline(false)
        for _ in 0..<60 { try await ana.say(String(repeating: "a long one ", count: 5000), to: ben) }
        try await courier.start()
        try await until(.seconds(20)) { carrier.taken.withLock { $0.count } >= 2 }
        let taken = carrier.taken.withLock { $0 }
        #expect(taken[1] - taken[0] < carrier.delay / 2)
        #expect(try await eventually { sink.received.count == 1 })
        await courier.close()
        sink.stop()
    }

    @Test func handingOverWaitsForTheRing() async throws {
        let sink = HTTPSink()
        let (ana, ben) = try await friends(targets: [PushTarget.post(url: sink.url.absoluteString)])
        let courier = Courier(me: ana.peer, engine: ana.engine, membership: ana.carriers.membership, carriers: [CountingCarrier()], doorbell: ana.carriers.doorbell)
        await ben.setOnline(false)
        try await ana.say("on my way out", to: ben)
        await courier.handOver()
        #expect(sink.received.count == 1)
        sink.stop()
    }

    @Test func aWebPushIsReadOnlyByTheDeviceAndACallHasItsOwnNoticeAndShortLife() async throws {
        let sink = HTTPSink(status: 201)
        let (device, signer, secret) = (P256.KeyAgreement.PrivateKey(), P256.Signing.PrivateKey(), Randomness.bytes(16))
        let bell = WebPushBell(
            url: sink.url, key: device.publicKey.x963Representation, secret: secret, signer: signer.rawRepresentation, waiting: Data("a message".utf8), call: Data("a call".utf8)
        )
        let (ana, ben) = try await friends(targets: [PushTarget(.webPush(bell))])
        for reason in [RingReason.waiting, .call] { await ana.carriers.doorbell.ring(ben.peer, for: reason) }
        #expect(try sink.received.map { try opened($0, by: device, secret: secret) } == [Data("a message".utf8), Data("a call".utf8)])
        #expect(sink.heads.map { head in ["ttl: 86400", "ttl: 60"].filter(head.lowercased().contains) } == [["ttl: 86400"], ["ttl: 60"]])
        let key = signer.publicKey.x963Representation.base64URL
        #expect(sink.heads.allSatisfy { $0.contains("Authorization: vapid t=") && $0.contains("k=\(key)") })
        sink.stop()
    }

    private func opened(_ body: Data, by device: P256.KeyAgreement.PrivateKey, secret: Data) throws -> Data {
        let body = Data(body), sender = body[21..<86]
        let shared = try device.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: sender))
        let input = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: secret, sharedInfo: Data("WebPush: info\0".utf8) + device.publicKey.x963Representation + sender, outputByteCount: 32)
        let content = HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: body[..<16], info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
        let nonce = HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: body[..<16], info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
        let text = try AES.GCM.open(AES.GCM.SealedBox(combined: nonce.withUnsafeBytes { Data($0) } + body[86...]), using: content)
        return text.dropLast()
    }

    @Test(arguments: ["https:/a", "ntfy://push.example/a"])
    func anAddressNoFriendWouldRingIsRefusedWhenItIsSet(_ address: String) async throws {
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, keeping: false) }
        let ana = try await world.person(named: "Ana")
        let url = try #require(URL(string: address))
        await #expect(throws: BurrowError.invalid) { try await ana.carriers.doorbell.set([.post(url)]) }
    }

    private func friends(targets: [PushTarget]) async throws -> (World.Node, World.Node) {
        try await friends(record: Wire.encode(targets))
    }

    private func friends(record: Data) async throws -> (World.Node, World.Node) {
        let world = World(schemas: [KeptParcels.schema]) { Carriers($0, keeping: false) }
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        for node in [ana, ben] { try await node.engine.register([note]) }
        try await world.befriend(ana, ben)
        try await ben.engine.apply(.setOwn(record), to: PushTarget.kind.name)
        await ana.engine.catchUp()
        try await until { await ana.carriers.knowsDoorbell(of: ben) }
        return (ana, ben)
    }
}

private final class CountingCarrier: Carrier {
    let route = CarrierRoute("counting")
    let delay = Duration.seconds(4)
    let openings = AsyncStream<Void> { $0.finish() }
    let taken = Mutex<[ContinuousClock.Instant]>([])

    func start(receiving: @escaping ParcelReceiver) async {}

    func carry(_ parcel: SealedParcel, to device: PeerDevice) async -> Handover {
        taken.withLock { $0.append(.now) }
        return .held(.mail)
    }

    func collect() async {}
}

private struct SharedGroup: GroupRoster {
    let group: GroupID
    let people: [PersonID]

    func groups() -> [GroupID] { [group] }
    func groups(sharedWith person: PersonID) -> [GroupID] { people.contains(person) ? [group] : [] }
    func rosters(sharedWith person: PersonID) -> [GroupID] { groups(sharedWith: person) }
    func members(of group: GroupID) -> [PersonID] { people }
    func authors(of group: GroupID) -> [PersonID] { people }
    func former(of group: GroupID) -> [PersonID: LogCut] { [:] }
    func limited(in group: GroupID) -> [PersonID: (cut: LogCut, posts: Bool)] { [:] }
    func moved(from group: GroupID) -> [PersonID] { [] }
    func basis(of group: GroupID) -> BurrowCore.Digest? { nil }
    func windows(of person: PersonID, in group: GroupID) -> ReaderWindows? { nil }
    func rosterWindows(of person: PersonID, in group: GroupID) -> ReaderWindows? { nil }
    func named() -> [GroupID: Set<PersonID>] { [group: Set(people)] }
}
