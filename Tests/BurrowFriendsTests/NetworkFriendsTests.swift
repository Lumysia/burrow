import BurrowCore
@testable import BurrowFriends
import BurrowNetwork
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestNetwork
import BurrowTestWorld
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(3)))
struct NetworkFriendsTests {
    let world = World(live: true)

    func live(_ net: TestNetwork, _ boards: TestBoards, only kinds: Set<BoardKind>, store: Store? = nil, secrets: MemorySecrets = MemorySecrets()) async throws -> Wiring {
        Wiring(store: try store ?? Store.inMemory(schemas: world.schemas), secrets: secrets, boards: try await Boards.start(boards.settings(only: kinds))) { local, directory, addresses in
            try await net.device(local, directory: directory, addresses: addresses).network
        }
    }

    @Test(arguments: [BoardKind.mainlineDHT, .nostr])
    func aFriendWhoWasOfflineFindsTheOtherThroughOneBoardAlone(_ kind: BoardKind) async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let createdAna = try LocalPerson.create(at: world.now)
        let anaLive = try await live(net, boards, only: [kind])
        let ana = try await world.node(createdAna.person, list: createdAna.list, wiring: anaLive)
        try await ana.people.setProfile(Profile(name: "Ana"))
        let createdBen = try LocalPerson.create(at: world.now)
        let ben = try await world.node(createdBen.person, list: createdBen.list, wiring: try await live(net, boards, only: [kind]))
        try await ben.people.setProfile(Profile(name: "Ben"))

        let invite = try await ana.area.makeInvite(uses: 1, validFor: .seconds(3600))
        try await ben.area.sendRequest(to: try await ben.area.lookUp(invite: invite.link))
        #expect(try await eventually(.seconds(30)) { await ana.relation(of: ben.peer.person) == .requestReceived })
        try await ana.area.accept(ben.peer.person)
        #expect(try await eventually(.seconds(30)) { await ben.name(of: ana.peer.person) == "Ana" })
        #expect(try await eventually(.seconds(30)) { await ana.circle.finding(of: ben.peer.person) != nil })

        await ana.close()
        try await ben.people.setProfile(Profile(name: "Ben, renamed"))
        let restarted = try await world.node(createdAna.person, list: nil, wiring: try await live(net, boards, only: [kind], store: anaLive.store, secrets: anaLive.secrets))
        #expect(await restarted.addresses.address(of: ben.peer) != nil)
        await restarted.engine.catchUp()
        #expect(try await eventually(.seconds(60)) { await restarted.name(of: ben.peer.person) == "Ben, renamed" })

        await restarted.close()
        await ben.close()
        await boards.stop()
        await net.stop()
    }

    @Test(arguments: [BoardKind.mainlineDHT, .nostr])
    func afterAFreshStartAFriendBringsTheHistoryBackAndTheLostPhoneStaysOut(_ kind: BoardKind) async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let note = KindDescriptor(name: "test.note", category: .message(version: 1), maximumBytes: 1024, retention: .forever)
        let created = try LocalPerson.create(at: world.now)
        let phoneLive = try await live(net, boards, only: [kind])
        let phone = try await world.node(created.person, list: created.list, wiring: phoneLive)
        try await phone.people.setProfile(Profile(name: "Ana"))
        let createdBen = try LocalPerson.create(at: world.now)
        let ben = try await world.node(createdBen.person, list: createdBen.list, wiring: try await live(net, boards, only: [kind]))
        for node in [phone, ben] { try await node.engine.register([note]) }
        let invite = try await phone.area.makeInvite(uses: 1, validFor: .seconds(3600))
        try await ben.area.sendRequest(to: try await ben.area.lookUp(invite: invite.link))
        #expect(try await eventually(.seconds(30)) { await phone.relation(of: ben.peer.person) == .requestReceived })
        try await phone.area.accept(ben.peer.person)
        let pair = LogScope(.pair(ben.peer.person), me: phone.peer.person)
        _ = try await phone.engine.append(AppPayload(kind: note.name, version: 1, bytes: Data("before".utf8)), to: pair)
        @Sendable func held(_ node: World.Node, from author: PeerDevice) async -> UInt64 {
            (try? await node.engine.database { db in try db.log(pair, author.device).contiguous }) ?? 0
        }
        #expect(try await eventually(.seconds(30)) { await held(ben, from: phone.peer) >= 2 })
        #expect(try await eventually(.seconds(30)) { await ben.circle.recovery(of: phone.peer.person) != nil })
        let before = await held(ben, from: phone.peer)
        await phone.close()

        let root = try RootKey(seed: try #require(try phoneLive.secrets.read(LocalPerson.rootSecret)))
        let fresh = try LocalPerson.recover(root, at: world.now)
        let ana = try await world.node(fresh.person, list: fresh.list, wiring: try await live(net, boards, only: [kind]))
        try await ana.engine.register([note])
        await ben.engine.catchUp()
        await ben.talk.catchUp()
        #expect(try await eventually(.seconds(60)) { await ana.relation(of: ben.peer.person) == .requestReceived })
        try await ana.area.accept(ben.peer.person)
        #expect(try await eventually(.seconds(60)) { await held(ana, from: phone.peer) == before })

        let stolen = try await world.node(created.person, list: nil, wiring: try await live(net, boards, only: [kind], store: phoneLive.store, secrets: phoneLive.secrets))
        try await stolen.engine.register([note])
        _ = try await stolen.engine.append(AppPayload(kind: note.name, version: 1, bytes: Data("after".utf8)), to: pair)
        await stolen.engine.catchUp()
        try await Task.sleep(for: .seconds(3))
        #expect(await held(ben, from: phone.peer) == before)
        #expect(await held(ana, from: phone.peer) == before)

        for node in [stolen, ana, ben] { await node.close() }
        await boards.stop()
        await net.stop()
    }
}
