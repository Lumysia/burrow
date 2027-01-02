@testable import BurrowCarriers
@testable import BurrowChats
@testable import BurrowCore
@testable import BurrowFriends
import BurrowNetwork
import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import GRDB
import Testing

struct NotesModule: ChatHolder {
    let chat: ChatModule
    let notes: Notes
    let boards: any FindingBoards
    let membership: PeopleMembership

    static let schemas = ChatModule.schemas + [NoteBook.schema]

    init(_ parts: NodeParts, delay: Duration = .milliseconds(200)) async throws {
        chat = try await ChatModule(parts)
        boards = parts.boards
        membership = parts.membership
        notes = Notes(me: parts.local.peer, engine: parts.engine, store: parts.store, membership: parts.membership, chats: chat.chats, boards: parts.boards, delay: delay, now: parts.now)
        await parts.engine.project(into: notes.book)
    }

    func start() async throws {
        try await chat.start()
        try await notes.start()
    }

    func close() async {
        await notes.close()
        await chat.close()
    }
}

extension World.Node {
    var notes: Notes { (module as! NotesModule).notes }

    func send(_ text: String, to other: World.Node) async throws -> MessageID {
        try await chat.conversations.send(Draft(.text(text)), to: .pair(other.peer.person))
    }

    func received(_ id: MessageID, from other: World.Node) async throws -> Message? {
        try await chat.message(MessageID(scope: .pair(other.peer.person), author: id.author, sequence: id.sequence))
    }

    func pair(with other: World.Node) -> LogScope {
        LogScope(.pair(other.peer.person), me: peer.person)
    }

    func noteKeys(of author: World.Node, with other: World.Node) -> [NoteKey] {
        notes.book.keys(of: author.peer.device, in: pair(with: other), now: world.now)
    }

    func noted(_ id: MessageID) async throws -> UInt64? {
        guard case .maximum(let values) = try await engine.state(of: NotedMark.kind.name) else { return nil }
        return values[try Wire.encode(LogKey(scope: LogScope(id.scope, me: peer.person), author: id.author))]
    }

    func allNoteKeys() throws -> [Data] {
        try notes.book.store.read { db in try Data.fetchAll(db, sql: "SELECT secret FROM carriers_note_keys") }
    }

    func sheet(to reader: World.Node) async -> NoteSheet? {
        guard let key = reader.noteKeys(of: self, with: self).first else { return nil }
        let slot = FindingSlot.note(key.secret, day: FindingSlot.day(at: world.now))
        for record in await (module as! NotesModule).boards.read(slot.board).records {
            if let bytes = slot.opened(record.value) { return try? Wire.decode(NoteSheet.self, from: bytes, limit: FindingSlot.capacity) }
        }
        return nil
    }
}

@Suite(.timeLimit(.minutes(2)))
struct NotesTests {
    let world = World(schemas: NotesModule.schemas) { try await NotesModule($0) }

    func friends(_ one: World.Node, _ other: World.Node) async throws {
        try await world.befriend(one, other)
        try await until { !one.noteKeys(of: other, with: other).isEmpty && !other.noteKeys(of: one, with: one).isEmpty }
    }

    @Test func handingOverPutsANoteTheDeviceHasNotNoticedYet() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await friends(ana, ben)
        await ben.setOnline(false)
        await ana.notes.close()
        let hi = try await ana.send("hi", to: ben)
        await ana.notes.handOver()
        #expect(await ana.sheet(to: ben)?.notes.map(\.dot.sequence) == [hi.sequence])
    }

    @Test func handingOverLeavesANoteTheBoardsAlreadyRefused() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await friends(ana, ben)
        await ben.setOnline(false)
        await ana.notes.close()
        let module = try #require(ana.module as? NotesModule)
        let boards = MemoryBoards()
        boards.setReachable(false)
        boards.holdPuts(true)
        let notes = Notes(me: ana.peer, engine: ana.engine, store: module.notes.book.store, membership: module.membership, chats: ana.chat.chats, boards: boards, now: { [world] in world.now })
        _ = try await ana.send("hi", to: ben)
        let leaving = Task { await notes.handOver() }
        try await until { boards.heldPuts == 1 }
        boards.releaseHeldPuts()
        await leaving.value

        let leavingAgain = Task { await notes.handOver() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(boards.heldPuts == 0)
        boards.holdPuts(false)
        boards.releaseHeldPuts()
        await leavingAgain.value
    }

    @Test func aNoteShowsWithoutWaitingForSlotsThatHoldNothing() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await friends(ana, ben)
        await ben.setOnline(false)
        let hi = try await ana.send("hi", to: ben)
        try await until { await ana.sheet(to: ben)?.notes.map(\.dot.sequence) == [hi.sequence] }
        world.boards.delayMisses(.seconds(30))
        let start = ContinuousClock.now
        let catching = Task { await ben.notes.catchUp() }
        try await until { try await ben.received(hi, from: ana) != nil }
        #expect(ContinuousClock.now - start < .seconds(5))
        catching.cancel()
    }

    @Test func aShortMessageReachesAnOfflineFriendThroughTheBoardsAndTicksOnlyAsFarAsItsSheetWent() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await friends(ana, ben)
        await ben.setOnline(false)

        let hi = try await ana.send("hi", to: ben)
        try await until { await ana.sheet(to: ben)?.notes.map(\.dot.sequence) == [hi.sequence] }
        await ben.notes.catchUp()
        let got = try #require(try await ben.received(hi, from: ana))
        #expect(got.content == .text("hi"))
        #expect(await ben.sheet(to: ana)?.acks == [Dot(device: ana.peer.device, sequence: hi.sequence)])
        await ana.notes.catchUp()
        #expect(try await ana.noted(hi) == hi.sequence)
        #expect(try await eventually { try await ana.chat.message(hi)?.delivery == .received })

        let long = try await ana.send(String(repeating: "long ", count: 400), to: ben)
        let short = try await ana.send("after the long one", to: ben)
        try await until { await ana.sheet(to: ben)?.notes.map(\.dot.sequence) == [short.sequence] }
        await ben.notes.catchUp()
        #expect(try await ben.received(short, from: ana) != nil)
        #expect(try await ben.received(long, from: ana) == nil)
        #expect(await ben.sheet(to: ana)?.acks == [Dot(device: ana.peer.device, sequence: short.sequence)])
        await ana.notes.catchUp()
        #expect(try await ana.noted(short) == hi.sequence)
        #expect(try await ana.chat.message(long)?.delivery == .local)
    }

    @Test func aBoardReaderWhoIsNotOneOfThePairLearnsNeitherWhoWroteNorHowMuch() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cai = try await world.person(named: "Cai")
        try await friends(ana, ben)
        try await friends(ana, cai)
        try await friends(ben, cai)
        await ben.setOnline(false)
        let key = try #require(ana.noteKeys(of: ana, with: ben).first)
        let today = FindingSlot.note(key.secret, day: FindingSlot.day(at: world.now))

        _ = try await ana.send("a", to: ben)
        try await until { await ana.sheet(to: ben)?.notes.count == 1 }
        let little = try #require(await world.boards.read(today.board).records.first)
        let text = String(repeating: "a longer note ", count: 30)
        _ = try await ana.send(text, to: ben)
        try await until { await ana.sheet(to: ben)?.notes.count == 2 }
        let more = try #require(await world.boards.read(today.board).records.first)

        #expect(Set(world.boards.values.map(\.count)) == [Boards.valueLimit])
        #expect(little.value.count == more.value.count)
        let known = try cai.allNoteKeys()
        #expect(!known.contains(key.secret))
        for secret in known {
            for day in [FindingSlot.day(at: world.now), FindingSlot.day(at: world.now) - 1] {
                #expect(FindingSlot.note(secret, day: day).opened(more.value) == nil)
            }
        }
        for secret in [ana.peer.person.bytes, ana.peer.device.bytes, ben.peer.person.bytes, ben.peer.device.bytes, Data(text.utf8)] {
            #expect(more.value.range(of: secret) == nil)
        }

        world.advance(days: 1)
        await ana.notes.catchUp()
        let tomorrow = FindingSlot.note(key.secret, day: FindingSlot.day(at: world.now))
        #expect(tomorrow.locator != today.locator)
        #expect(await world.boards.read(tomorrow.board).records.first?.value.count == Boards.valueLimit)
    }

    @Test func aRenewedKeyStillReachesAFriendWhoOnlyHoldsTheOldOne() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await friends(ana, ben)
        await ben.setOnline(false)
        world.advance(days: 8)
        await ana.notes.catchUp()
        #expect(ana.noteKeys(of: ana, with: ben).count == 2)
        #expect(ben.noteKeys(of: ana, with: ana).count == 1)

        let later = try await ana.send("a week later", to: ben)
        try await until { await ana.sheet(to: ben)?.notes.isEmpty == false }
        await ben.notes.catchUp()
        #expect(try await ben.received(later, from: ana)?.content == .text("a week later"))
    }

    @Test func aNoteTheReaderFailedToStoreIsNotAcknowledged() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await friends(ana, ben)
        await ben.setOnline(false)
        let id = try await ana.send("Meet at four", to: ben)
        try await until { await ana.sheet(to: ben)?.notes.count == 1 }
        try await ben.notes.book.store.write { db in
            try db.execute(sql: "CREATE TRIGGER failing BEFORE INSERT ON chat_messages WHEN NEW.note = 1 BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        }
        await ben.notes.catchUp()
        try #require(try await ben.received(id, from: ana) == nil)
        await ana.notes.catchUp()
        #expect(try await ana.noted(id) != id.sequence)
        #expect(try await ana.chat.message(id)?.delivery != .received)
    }

    @Test func anEditedNoteCarriesTheCurrentText() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await friends(ana, ben)
        await ben.setOnline(false)
        let id = try await ana.send("Meet at four", to: ben)
        try await ana.chat.conversations.edit(id, to: .text("Meet at five"))
        world.advance(days: 2)
        await ana.notes.catchUp()
        await ben.notes.catchUp()
        #expect(try await ben.received(id, from: ana)?.content == .text("Meet at five"))
    }

    @Test func aRetractedNoteIsNeverPublishedAgain() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await friends(ana, ben)
        await ben.setOnline(false)
        let id = try await ana.send("Meet at four", to: ben)
        try await until { await ana.sheet(to: ben)?.notes.count == 1 }
        try await ana.chat.conversations.retract(id)
        world.advance(days: 2)
        await ana.notes.catchUp()
        await ben.notes.catchUp()
        #expect(try await ben.received(id, from: ana) == nil)
        #expect(await ana.sheet(to: ben)?.notes.allSatisfy { $0.payload == nil } ?? true)
    }
}
