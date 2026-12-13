import BurrowCore
@testable import BurrowFriends
import BurrowNetwork
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(3)))
struct NetworkFriendsTests {
    let world = FriendsWorld(live: true)

    func live(_ net: TestNetwork, _ boards: TestBoards, only kinds: Set<BoardKind>, store: Store? = nil, secrets: MemorySecrets = MemorySecrets()) async throws -> Live {
        Live(store: try store ?? Store.inMemory(schemas: FriendsWorld.schemas), secrets: secrets, boards: try await Boards.start(boards.settings(only: kinds))) { local, directory, addresses in
            try await net.device(local, directory: directory, addresses: addresses).network
        }
    }

    @Test(arguments: [BoardKind.mainlineDHT, .nostr])
    func aFriendWhoWasOfflineFindsTheOtherThroughOneBoardAlone(_ kind: BoardKind) async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let createdAna = try LocalPerson.create(at: world.now)
        let anaLive = try await live(net, boards, only: [kind])
        let ana = try await world.node(createdAna.person, list: createdAna.list, live: anaLive)
        try await ana.people.setProfile(Profile(name: "Ana"))
        let createdBen = try LocalPerson.create(at: world.now)
        let ben = try await world.node(createdBen.person, list: createdBen.list, live: try await live(net, boards, only: [kind]))
        try await ben.people.setProfile(Profile(name: "Ben"))

        let invite = try await ana.area.makeInvite(uses: 1, validFor: .seconds(3600))
        try await ben.area.sendRequest(to: try await ben.area.lookUp(invite: invite.link))
        #expect(try await eventually(.seconds(30)) { await ana.relation(of: ben.peer.person) == .requestReceived })
        try await ana.area.accept(ben.peer.person)
        #expect(try await eventually(.seconds(30)) { await ben.name(of: ana.peer.person) == "Ana" })
        #expect(try await eventually(.seconds(30)) { await ana.circle.finding(of: ben.peer.person) != nil })

        await ana.close()
        try await ben.people.setProfile(Profile(name: "Ben, renamed"))
        let restarted = try await world.node(createdAna.person, list: nil, live: try await live(net, boards, only: [kind], store: anaLive.store, secrets: anaLive.secrets))
        #expect(await restarted.addresses.address(of: ben.peer) != nil)
        await restarted.engine.catchUp()
        #expect(try await eventually(.seconds(60)) { await restarted.name(of: ben.peer.person) == "Ben, renamed" })

        await restarted.close()
        await ben.close()
        await boards.stop()
        await net.stop()
    }
}
