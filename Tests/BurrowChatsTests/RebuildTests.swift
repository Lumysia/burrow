import BurrowCore
@testable import BurrowChats
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import GRDB
import Testing

@Suite(.timeLimit(.minutes(2)))
struct RebuildTests {
    let world = chatsWorld()
    let folder = FileManager.default.temporaryDirectory.appending(path: "burrow-rebuild-\(UUID().uuidString)")
    let upgraded = FileManager.default.temporaryDirectory.appending(path: "burrow-rebuild-\(UUID().uuidString)")
    let secrets = MemorySecrets()

    func wiring(_ folder: URL) throws -> Wiring {
        Wiring(store: try Store(folder: folder, schemas: world.schemas), secrets: secrets, boards: world.boards) { [world] local, _, _ in world.network.node(for: local.peer) }
    }

    func snapshot(_ node: World.Node, _ scopes: [Scope]) async throws -> [[Message]] {
        var all: [[Message]] = []
        for scope in scopes { all.append(try await node.messages(scope)) }
        return all
    }

    @Test func aReopenedDeviceShowsItsNewestMomentsWithoutBeingAsked() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let created = try LocalPerson.create(at: world.now)
        let first = try wiring(folder)
        let ana = try await world.node(created.person, list: created.list, wiring: first)
        let ben = try await world.person(named: "Ben")
        try await world.meet([ana, ben])
        try await world.befriend(ana, ben)
        world.advance(seconds: 1)
        _ = try await ana.moments.post("Low tide", attachments: [], to: .friends([ben.peer.person]))
        world.advance(seconds: 1)
        let harbour = try await ben.moments.post("Harbour lights", attachments: [], to: .friends([ana.peer.person]))
        try await until { try await ana.moment(harbour) != nil }
        await ana.close()
        first.store.close()

        let second = try wiring(folder)
        let reopened = try await world.node(try #require(try LocalPerson.load(from: second.store, secrets: secrets)), list: nil, wiring: second)
        let feed = reopened.moments.feed
        #expect(await MainActor.run { feed.moments.map(\.text) } == ["Harbour lights", "Low tide"])
        #expect(await MainActor.run { feed.hasOlder } == false)
    }

    @Test func aChangedProjectionSchemaIsRebuiltFromTheLogAndTheKeptTables() async throws {
        defer { for folder in [folder, upgraded] { try? FileManager.default.removeItem(at: folder) } }
        let created = try LocalPerson.create(at: world.now)
        let first = try wiring(folder)
        let ana = try await world.node(created.person, list: created.list, wiring: first)
        try await ana.people.setProfile(Profile(name: "Ana"))
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.meet([ana, ben, cy])
        try await world.befriend(ana, ben)
        try await world.befriend(ana, cy)

        let pair = Scope.pair(ben.peer.person)
        world.advance(seconds: 1)
        let hello = try await ana.conversations.send(Draft(.text("hello")), to: pair)
        world.advance(seconds: 1)
        _ = try await ben.conversations.send(Draft(.text("one")), to: .pair(ana.peer.person))
        world.advance(seconds: 1)
        _ = try await ben.conversations.send(Draft(.text("two")), to: .pair(ana.peer.person))
        try await until { try await ana.messages(pair).count == 3 }
        try await ana.conversations.markRead(in: pair)
        try await until { try await ben.messages(.pair(ana.peer.person)).count == 3 }
        try await ben.conversations.markRead(in: .pair(ana.peer.person))
        try await until { try await ana.message(hello)?.status == .read }

        let group = try await ana.groups.create(name: "Crew", members: [GroupMember(person: ben.peer.person, role: .member), GroupMember(person: cy.peer.person, role: .member)])
        world.advance(seconds: 1)
        _ = try await ana.conversations.send(Draft(.text("crew")), to: .group(group))
        try await until { try await cy.messages(.group(group)).map(\.content) == [.text("crew")] }
        try await until { await MainActor.run { cy.directory.groups[group]?.myRole } == .member }
        world.advance(seconds: 1)
        _ = try await cy.conversations.send(Draft(.text("aye")), to: .group(group))
        try await until { try await ana.messages(.group(group)).count == 2 }
        let ferry = try await ben.groups.create(name: "Ferry", members: [GroupMember(person: ana.peer.person, role: .member)])
        world.advance(seconds: 1)
        _ = try await ben.conversations.send(Draft(.text("aboard")), to: .group(ferry))
        try await until { try await ana.messages(.group(ferry)).count == 1 }
        try await until { await MainActor.run { ana.directory.groups[ferry]?.myRole } == .member }

        await ana.setOnline(false)
        world.advance(seconds: 1)
        let noted = try await ben.conversations.send(Draft(.text("noted")), to: .pair(ana.peer.person))
        let scope = LogScope(.pair(ben.peer.person), me: ana.peer.person)
        let dot = Dot(device: noted.author, sequence: noted.sequence)
        let entry = try #require(try await ben.engine.entry(dot, in: scope)?.decoded())
        guard case .message(let payload) = entry.content else { Issue.record("not a message"); return }
        #expect(await ana.chats.receiveNote(in: scope, dot: dot, time: entry.time, payload: payload))
        try await until { try await ana.messages(pair).count == 4 }

        try await until { await ana.item(pair)?.last?.content == .text("noted") }
        try await until { await ana.item(.group(group))?.last?.content == .text("aye") }
        let scopes = [pair, Scope.group(group), Scope.group(ferry)]
        let before = try await snapshot(ana, scopes)
        let items = await ana.items()
        await ben.setOnline(false)
        await cy.setOnline(false)
        await ana.close()
        try FileManager.default.createDirectory(at: upgraded, withIntermediateDirectories: true)
        let copy = try DatabaseQueue(path: upgraded.appending(path: "burrow.sqlite").path)
        try await copy.writeWithoutTransaction { copied in try first.store.read { try $0.backup(to: copied) } }
        try await copy.write { db in try db.execute(sql: "UPDATE burrow_schema SET fingerprint = 'older' WHERE derived = 1") }
        try copy.close()

        let second = try wiring(upgraded)
        #expect(try await second.store.read { try $0.pendingRebuilds() } == ["chats", "groups", "moments"])
        let reopened = try await world.node(try #require(try LocalPerson.load(from: second.store, secrets: secrets)), list: nil, wiring: second)
        #expect(try await snapshot(reopened, scopes) == before)
        #expect(await MainActor.run { reopened.directory.groups[ferry]?.myRole } == .member)
        #expect(try await eventually { await reopened.items() == items })
        #expect(try await second.store.read { try $0.pendingRebuilds() }.isEmpty)
    }

    @Test func aGroupFromBeforeTheFormatChangedStaysReadableUntilItIsTakenOffTheList() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let created = try LocalPerson.create(at: world.now)
        let first = try wiring(folder)
        let ana = try await world.node(created.person, list: created.list, wiring: first)
        let id = try await ana.groupFromBefore(named: "Old crew", saying: "low tide")
        try await until { try await ana.messages(.group(id)).map(\.content) == [.text("low tide")] }
        try await first.store.write { db in try db.execute(sql: "UPDATE burrow_schema SET fingerprint = 'older' WHERE derived = 1") }
        await ana.close()
        first.store.close()

        let second = try wiring(folder)
        let reopened = try await world.node(try #require(try LocalPerson.load(from: second.store, secrets: secrets)), list: nil, wiring: second)
        #expect(await MainActor.run { reopened.directory.groups[id]?.isOutdated } == true)
        #expect(try await reopened.messages(.group(id)).map(\.content) == [.text("low tide")])
        try await until { await reopened.item(.group(id))?.last?.content == .text("low tide") }
        try await reopened.conversations.hide(.group(id))
        try await until { await reopened.item(.group(id)) == nil }
    }
}
