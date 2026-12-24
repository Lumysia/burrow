import BurrowCore
@testable import BurrowChats
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct HostileContentTests {
    struct Rogue {
        let node: World.Node
        let key: SigningKey
    }

    struct RawEntry: Codable {
        let body: Data
        let signature: Signature
    }

    let world = chatsWorld()

    func rogue() async throws -> Rogue {
        let created = try LocalPerson.create(at: world.now)
        let node = try await world.node(created.person, list: created.list)
        try await node.people.setProfile(Profile(name: "Mal"))
        return Rogue(node: node, key: created.person.signer)
    }

    func widened(_ value: some Encodable) throws -> Data {
        let largest = Data([0x7f]) + Data(repeating: 0xff, count: 7)
        var bytes = try Wire.encode(value)
        let found = try #require(bytes.range(of: largest))
        bytes[found.lowerBound] = 0xff
        return bytes
    }

    func send(_ kind: KindDescriptor, _ bytes: Data, from rogue: Rogue, to node: World.Node) async throws {
        guard case .message(let version, _) = kind.category else { throw BurrowError.invalid }
        let scope = LogScope(.pair(node.peer.person), me: rogue.node.peer.person)
        _ = try await rogue.node.engine.append(AppPayload(kind: kind.name, version: version, bytes: bytes), to: scope)
    }

    func stillHears(_ rogue: Rogue, at node: World.Node) async throws -> Bool {
        let sent = try await rogue.node.conversations.send(Draft(.text("still here")), to: .pair(node.peer.person))
        let seen = MessageID(scope: .pair(rogue.node.peer.person), author: sent.author, sequence: sent.sequence)
        return try await eventually { try await node.message(seen) != nil }
    }

    func widest(_ device: DeviceID) -> Dot { Dot(device: device, sequence: UInt64(Int64.max)) }

    @Test func aChangeToAnImpossibleMessageIsIgnored() async throws {
        let ana = try await world.person(named: "Ana")
        let mal = try await rogue()
        try await world.befriend(mal.node, ana)
        try await send(ChatKinds.change, widened(ChatChange.retract(target: widest(ana.peer.device))), from: mal, to: ana)
        #expect(try await stillHears(mal, at: ana))
    }

    @Test func aCopyOfAnImpossibleCommentIsIgnored() async throws {
        let ana = try await world.person(named: "Ana")
        let mal = try await rogue()
        try await world.befriend(mal.node, ana)
        let invented = try LocalPerson.create(at: world.now)
        let author = invented.person.peer.device
        let change = MomentChange(moment: try #require(MomentKinds.id(author: mal.node.peer.person, salt: Data(count: 16))), action: .like(true), madeAt: nil)
        let body = EntryBody(
            scope: LogScope(.pair(invented.person.peer.person), me: mal.node.peer.person), author: author, sequence: UInt64(Int64.max), previous: nil, basis: nil,
            time: HybridTime(milliseconds: world.now, counter: 0, device: author), content: .message(try ChatKinds.payload(MomentKinds.change, change))
        )
        let bytes = try widened(body)
        let raw = RawEntry(body: bytes, signature: invented.person.signer.sign(bytes, for: .logEntry))
        let entry = try Wire.decode(SignedEntry.self, from: Wire.encode(raw), limit: SignedEntry.maximumBytes)
        try await send(MomentKinds.copy, Wire.encode(MomentCopy(entry: entry, list: invented.list)), from: mal, to: ana)
        #expect(try await stillHears(mal, at: ana))
    }

    @Test func aFriendCannotMoveTheEndOfARemovedDevice() async throws {
        let ana = try await world.person(named: "Ana")
        let spare = try await world.device(of: ana)
        let mal = try await rogue()
        try await world.befriend(mal.node, ana)
        try await until { try await !spare.engine.positions(of: ana.peer.device).isEmpty }
        try await ana.people.remove(spare.peer.device)
        let (theirs, mine) = (LogScope(.pair(ana.peer.person), me: mal.node.peer.person), LogScope(.pair(mal.node.peer.person), me: ana.peer.person))
        try await until { try ana.people.ends.end(spare.peer.device, in: mine).note != nil }
        for sequence in [UInt64(5000), UInt64(Int64.max)] {
            let body = EntryBody(
                scope: theirs, author: spare.peer.device, sequence: sequence, previous: nil, basis: nil,
                time: HybridTime(milliseconds: world.now, counter: 0, device: spare.peer.device), content: .message(try ChatKinds.payload(PeopleKinds.deviceEnd, DeviceEnd(person: ana.peer.person, device: spare.peer.device, end: nil)))
            )
            let held = DeviceHeld(person: ana.peer.person, last: try SignedEntry(body, signedBy: mal.key))
            try await send(PeopleKinds.deviceHeld, Wire.encode(held), from: mal, to: ana)
        }
        #expect(try await stillHears(mal, at: ana))
        let end = try ana.people.ends.end(spare.peer.device, in: mine)
        let written = try await spare.engine.positions(of: spare.peer.device)[mine] ?? 0
        #expect(try #require(end.note).sequence <= written)
        #expect(end.freeze ?? 0 <= written)
    }

    @Test func aFriendWhoHoldsMoreOfARemovedDeviceMovesItsEndByShowingTheEntry() async throws {
        let ana = try await world.person(named: "Ana")
        let spare = try await world.device(of: ana)
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ben, ana)
        let pair = LogScope(.pair(ben.peer.person), me: ana.peer.person)
        try await until { await spare.people.membership.scopes().contains(pair) }
        await ana.setOnline(false)
        let sent = try await spare.conversations.send(Draft(.text("before I was removed")), to: .pair(ben.peer.person))
        let seen = MessageID(scope: .pair(ana.peer.person), author: sent.author, sequence: sent.sequence)
        try await until { try await ben.message(seen) != nil }
        await spare.setOnline(false)
        try await ana.people.remove(spare.peer.device)
        #expect(try ana.people.ends.end(spare.peer.device, in: pair).freeze ?? 0 < sent.sequence)
        await ana.setOnline(true)
        try await until { try ana.people.ends.end(spare.peer.device, in: pair).note?.sequence ?? 0 >= sent.sequence }
        #expect(try await eventually { try await ana.message(sent) != nil })
    }

    @Test func aReceivingKeyFromTheEndOfTimeIsNotUsed() async throws {
        let ana = try await world.person(named: "Ana")
        let mal = try await rogue()
        try await world.befriend(mal.node, ana)
        try await until { await ana.people.membership.sealingKey(of: mal.node.peer) != nil }
        let key = ReceivingKey(key: OpeningKey.generate().sealingKey, issued: UInt64(Int64.max))
        try await mal.node.engine.apply(.setOwn(widened(key)), to: PeopleKinds.receivingKey.name)
        try await until { await ana.people.membership.sealingKey(of: mal.node.peer) == nil }
        #expect(try await stillHears(mal, at: ana))
    }
}
