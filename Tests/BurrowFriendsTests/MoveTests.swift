import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct MoveTests {
    let world = World()

    func keeper() async throws -> (World.Node, Wiring) {
        let created = try LocalPerson.create(at: world.now)
        let store = try Store.inMemory(schemas: world.schemas)
        let wiring = Wiring(store: store, secrets: MemorySecrets(), boards: world.boards) { [world] local, _, _ in world.network.node(for: local.peer) }
        return (try await world.node(created.person, list: created.list, wiring: wiring), wiring)
    }

    func reopened(_ wiring: Wiring) throws -> LocalPerson {
        try #require(try LocalPerson.load(from: wiring.store, secrets: wiring.secrets))
    }

    @Test func aReplacedRootTakesTheFriendshipAlongOnceConfirmed() async throws {
        let (ana, wiring) = try await keeper()
        try await ana.people.setProfile(Profile(name: "Ana"))
        let ben = try await world.person(named: "Ben")
        try await world.meet([ana, ben])
        try await world.befriend(ana, ben)
        try await ana.area.setNickname("Benny", for: ben.peer.person)

        _ = try await ana.people.replaceRoot()
        #expect(try await eventually { (try? ben.people.book.moved(ana.peer.person)) != nil })
        let moved = try #require(try ben.people.book.moved(ana.peer.person))
        #expect(try await eventually { (try? await ben.people.identity(of: ana.peer.person)) == .changed(to: moved.new) })
        try await ben.people.confirm(ana.peer.person)
        #expect(try await eventually { await ben.relation(of: moved.new) == .friend })
        #expect(try await eventually { await ben.relation(of: ana.peer.person) == nil })

        await ana.close()
        await ben.setOnline(false)
        let reopened = try reopened(wiring)
        #expect(reopened.peer.person == moved.new)
        let newAna = try await world.node(reopened, list: nil, wiring: wiring)
        #expect(await newAna.relation(of: ben.peer.person) == .friend)
        #expect(await MainActor.run { newAna.directory.person(ben.peer.person)?.nickname } == "Benny")
        await newAna.addresses.publishAgain()
        #expect(await world.resolver(for: ben).address(of: newAna.peer) != nil)
        #expect(await world.resolver(for: newAna).address(of: ben.peer) != nil)
        await ben.setOnline(true)
        await newAna.engine.catchUp()
        #expect(try await eventually { await ben.name(of: moved.new) == "Ana" })
    }

    @Test func aRemovalNotYetToldWhenAMoveIsConfirmedReachesTheNewIdentity() async throws {
        let (ana, wiring) = try await keeper()
        try await ana.people.setProfile(Profile(name: "Ana"))
        let ben = try await world.person(named: "Ben")
        try await world.meet([ana, ben])
        try await world.befriend(ana, ben)
        let old = ana.peer.person

        _ = try await ana.people.replaceRoot()
        try #require(try await eventually { (try? ben.people.book.moved(old)) != nil })
        await ben.setOnline(false)
        await ana.close()
        try await ben.area.remove(old)
        try #require(await ben.talk.needsTelling(old))
        try await ben.people.confirm(old)
        let new = try reopened(wiring).peer.person
        #expect(try await eventually { await ben.talk.needsTelling(new) })
        #expect(try await eventually { ben.circle.state.bonds[old]?.owes == false })

        let newAna = try await world.node(reopened(wiring), list: nil, wiring: wiring)
        #expect(await newAna.relation(of: ben.peer.person) == .friend)
        await ben.setOnline(true)
        try await world.meet([newAna, ben])
        _ = try await ben.network.link(to: newAna.peer)
        await ben.talk.catchUp()
        #expect(try await eventually { await newAna.relation(of: ben.peer.person) != .friend })
        #expect(try await eventually { await !ben.talk.needsTelling(new) })
        #expect(ben.circle.state.bonds[new]?.owes == false)
    }

    @Test func aFailedRootReplacementKeepsTheKeeperRootAcrossAReopen() async throws {
        let (ana, wiring) = try await keeper()
        _ = try await ana.people.keeperList()
        try await wiring.store.database.write { db in
            try db.execute(sql: "CREATE TRIGGER failing BEFORE INSERT ON sync_entries BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        }
        await #expect(throws: BurrowError.self) { _ = try await ana.people.replaceRoot() }
        try await wiring.store.database.write { db in try db.execute(sql: "DROP TRIGGER failing") }
        await ana.close()
        let reopened = try reopened(wiring)
        #expect(reopened.peer == ana.peer)
        #expect(reopened.root?.person == ana.peer.person)
        let again = try await world.node(reopened, list: nil, wiring: wiring)
        #expect((try? await again.people.keeperList()) != nil)
    }
}
