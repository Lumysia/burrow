import BurrowCore
import BurrowFriends
import BurrowNetwork
@testable import BurrowLive
import BurrowPeople
import BurrowTestNetwork
import BurrowTestWorld
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(3)))
struct NetworkLiveTests {
    let world = World.live(true)

    func wiring(_ net: TestNetwork, _ boards: TestBoards) async throws -> Wiring {
        Wiring(store: try Store.inMemory(schemas: world.schemas), secrets: MemorySecrets(), boards: try await Boards.start(boards.settings(only: [.nostr]))) { local, directory, addresses in
            try await net.device(local, directory: directory, addresses: addresses).network
        }
    }

    func friends(on net: TestNetwork, _ boards: TestBoards) async throws -> (World.Node, World.Node) {
        let createdAna = try LocalPerson.create(at: world.now)
        let ana = try await world.node(createdAna.person, list: createdAna.list, wiring: try await wiring(net, boards))
        let createdBen = try LocalPerson.create(at: world.now)
        let ben = try await world.node(createdBen.person, list: createdBen.list, wiring: try await wiring(net, boards))
        let invite = try await ana.area.makeInvite(uses: 1, validFor: .seconds(3600))
        try await ben.area.sendRequest(to: try await ben.area.lookUp(invite: invite.link))
        try await until(.seconds(30)) { await ana.relation(of: ben.peer.person) == .requestReceived }
        try await ana.area.accept(ben.peer.person)
        try await until(.seconds(30)) { await ben.relation(of: ana.peer.person) == .friend }
        return (ana, ben)
    }

    @Test func presenceTravelsOverRealLinksAndEndsWithTheDevice() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let (ana, ben) = try await friends(on: net, boards)

        try await ana.live.setActivity(Data("racing".utf8))
        #expect(try await eventually(.seconds(30)) { await ben.presence(of: ana.peer.person) == .online(Activity(payload: Data("racing".utf8))) })
        #expect(try await eventually(.seconds(30)) { await ana.presence(of: ben.peer.person) == .online(nil) })

        await ben.close()
        #expect(try await eventually(.seconds(60)) { await ana.presence(of: ben.peer.person)?.isOnline == false })

        await ana.close()
        await boards.stop()
        await net.stop()
    }
}
