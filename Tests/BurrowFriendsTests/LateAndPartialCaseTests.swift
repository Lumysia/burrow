import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(1)))
struct LateAndPartialCaseTests {
    let world = World()

    func ask(_ from: World.Node, _ to: World.Node) async throws {
        try await from.area.sendRequest(to: try await from.talk.lookUp(try await to.invite()))
        try await until { await to.relation(of: from.peer.person) == .requestReceived }
        try await until { await !from.talk.needsTelling(to.peer.person) }
    }

    func answer(_ accept: Bool, _ node: World.Node, _ person: PersonID) async throws {
        if accept { try await node.area.accept(person) } else { try await node.area.decline(person) }
    }

    func sharedNode() async throws -> (World.Node, Wiring, MemorySecrets, Store) {
        let created = try LocalPerson.create(at: world.now)
        let secrets = MemorySecrets()
        let store = try Store.inMemory(schemas: world.schemas)
        let wiring = Wiring(store: store, secrets: secrets, boards: world.boards) { [world] local, _, _ in world.network.node(for: local.peer) }
        return (try await world.node(created.person, list: created.list, wiring: wiring), wiring, secrets, store)
    }

    @Test(arguments: [true, false])
    func anAnswerReachingADeviceThatMissedTheRequestIsKeptForIt(_ accept: Bool) async throws {
        let phone = try await world.person(named: "Kai")
        let tablet = try await world.device(of: phone)
        let other = try await world.person(named: "Rei")
        let asker = phone.peer.person
        let target = other.peer.person
        try await until { tablet.circle.state.codeSalt != nil }
        await tablet.setOnline(false)
        try await ask(phone, other)
        await phone.setOnline(false)
        await tablet.setOnline(true)
        try #require(tablet.circle.state.stage(of: target) == nil)
        await other.setOnline(false)
        try await answer(accept, other, asker)
        await other.setOnline(true)
        await other.talk.catchUp()
        #expect(try await eventually { await !other.talk.needsTelling(asker) })
        #expect(tablet.circle.state.bonds[target]?.theirs == other.circle.state.bonds[asker]?.mine)
        await phone.setOnline(true)
        await tablet.engine.catchUp()
        await phone.engine.catchUp()
        let expected: FriendStage = accept ? .friend : .ended
        #expect(try await eventually { phone.circle.state.stage(of: target) == expected && tablet.circle.state.stage(of: target) == expected })
        #expect(other.circle.state.stage(of: asker) == expected)
    }

    @Test(arguments: [true, false])
    func syncingARenewedRequestKeepsTheAnswerGivenToIt(_ accept: Bool) async throws {
        let phone = try await world.person(named: "Kai")
        let tablet = try await world.device(of: phone)
        let other = try await world.person(named: "Rei")
        let asker = phone.peer.person
        let target = other.peer.person
        try await ask(phone, other)
        await phone.engine.catchUp()
        try await until { tablet.circle.state.stage(of: target) == .sent }
        await tablet.setOnline(false)
        try await phone.area.sendRequest(to: try await phone.talk.lookUp(try await other.invite()))
        await phone.setOnline(false)
        await tablet.setOnline(true)
        try await answer(accept, other, asker)
        await other.talk.catchUp()
        let expected: FriendStage = accept ? .friend : .ended
        try await until { tablet.circle.state.stage(of: target) == expected }
        try await until { await !other.talk.needsTelling(asker) }
        await phone.setOnline(true)
        await tablet.engine.catchUp()
        await phone.engine.catchUp()
        await phone.talk.catchUp()
        await tablet.talk.catchUp()
        await other.talk.catchUp()
        #expect(try await eventually { phone.circle.state.stage(of: target) == expected })
        #expect(tablet.circle.state.stage(of: target) == expected)
        #expect(other.circle.state.stage(of: asker) == expected)
    }

    @Test func aLateReplyToACancellationLeavesTheNextRequestAlone() async throws {
        let phone = try await world.person(named: "Kai")
        let other = try await world.person(named: "Rei")
        let peer = other.peer
        let asker = phone.peer.person
        try await ask(phone, other)
        await other.setOnline(false)
        try await phone.area.remove(peer.person)
        let cancel = phone.circle.state.bonds[peer.person]!
        let late = try #require(await other.circle.hear(cancel.mine, seen: cancel.theirs, request: nil, from: phone.peer, allowed: true))
        try #require(other.circle.state.stage(of: asker) == .ended)
        await other.setOnline(true)
        try await ask(phone, other)
        _ = await phone.circle.hear(late.bond.mine, seen: late.bond.theirs, request: nil, from: peer, allowed: false)
        #expect(phone.circle.state.stage(of: peer.person) == .sent)
        #expect(phone.circle.state.bonds[peer.person]?.ask != nil)
        #expect(other.circle.state.stage(of: asker) == .received)
    }

    @Test func aRequestSentWhileAnOlderWordSettlesKeepsItsAskAndRoute() async throws {
        let phone = try await world.person(named: "Kai")
        let other = try await world.person(named: "Rei")
        let peer = other.peer
        try await ask(phone, other)
        await other.setOnline(false)
        try await phone.area.remove(peer.person)
        let cancel = try #require(phone.circle.state.bonds[peer.person])
        let introduced = Introduced(device: peer.device, address: cancel.devices[peer.device] ?? nil, way: nil, profile: cancel.profile ?? Profile(name: "Rei"))
        async let settled = phone.circle.hear(nil, seen: cancel.mine, request: nil, from: peer, allowed: false)
        async let sent: Void = phone.circle.send(introduced, to: peer.person)
        _ = await settled
        try await sent
        let bond = try #require(phone.circle.state.bonds[peer.person])
        #expect(bond.stage == .sent)
        #expect(bond.ask != nil)
        #expect(bond.devices.keys.contains(peer.device))
        #expect(bond.profile == introduced.profile)
    }

    @Test(arguments: [true, false])
    func anAnswerOwedAcrossMyRootReplacementIsStillDelivered(_ accept: Bool) async throws {
        let (responder, wiring, secrets, store) = try await sharedNode()
        let phone = try await world.person(named: "Kai")
        try await world.meet([responder, phone])
        try await ask(phone, responder)
        let asker = phone.peer.person
        let old = responder.peer.person
        await phone.setOnline(false)
        try await answer(accept, responder, asker)
        _ = try await responder.people.replaceRoot()
        await responder.close()
        let loaded = try #require(try LocalPerson.load(from: store, secrets: secrets))
        let moved = try await world.node(loaded, list: nil, wiring: wiring)
        try #require(moved.peer.person != old)
        #expect(await moved.talk.needsTelling(asker))
        await phone.setOnline(true)
        try await world.meet([moved, phone])
        await moved.talk.catchUp()
        let expected: FriendStage = accept ? .friend : .ended
        #expect(try await eventually { phone.circle.state.stage(of: old) == expected })
        #expect(try phone.people.book.moved(old)?.new == moved.peer.person)
        #expect(try await eventually { await !moved.talk.needsTelling(asker) })
        guard accept else { return }
        try await phone.people.confirm(old)
        #expect(try await eventually { await phone.relation(of: moved.peer.person) == .friend && phone.circle.state.stage(of: old) == .ended })
    }

    @Test func aFriendConfirmedJustBeforeAStopFollowsOnTheNextStart() async throws {
        let (keeper, wiring, secrets, store) = try await sharedNode()
        let friend = try await world.person(named: "Rei")
        try await world.meet([keeper, friend])
        try await world.befriend(keeper, friend)
        let old = friend.peer.person
        _ = try await friend.people.replaceRoot()
        try await until { (try? keeper.people.book.moved(old)) != nil }
        let new = try #require(try keeper.people.book.moved(old)).new
        await keeper.circle.close()
        try await keeper.people.confirm(old)
        await keeper.close()
        let loaded = try #require(try LocalPerson.load(from: store, secrets: secrets))
        let reopened = try await world.node(loaded, list: nil, wiring: wiring)
        #expect(try await eventually { await reopened.relation(of: new) == .friend })
        #expect(await reopened.relation(of: old) == nil)
    }
}
