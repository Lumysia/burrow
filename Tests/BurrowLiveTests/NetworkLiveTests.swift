import BurrowCore
import BurrowFriends
import BurrowNetwork
@testable import BurrowLive
import BurrowPeople
import BurrowTestNetwork
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

@Suite(.serialized, .timeLimit(.minutes(3)))
struct NetworkLiveTests {
    let world = World.live(true)

    func wiring(_ net: TestNetwork, _ boards: TestBoards) async throws -> Wiring {
        Wiring(store: try Store.inMemory(schemas: world.schemas), secrets: MemorySecrets(), boards: try await Boards.start(boards.settings(only: [.nostr]))) { local, directory, addresses in
            try await net.device(local, directory: directory, addresses: addresses).network
        }
    }

    func node(on net: TestNetwork, _ boards: TestBoards) async throws -> World.Node {
        let created = try LocalPerson.create(at: world.now)
        return try await world.node(created.person, list: created.list, wiring: try await wiring(net, boards))
    }

    func friends(on net: TestNetwork, _ boards: TestBoards) async throws -> (World.Node, World.Node) {
        let ana = try await node(on: net, boards)
        let ben = try await node(on: net, boards)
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

    @Test func aChannelRidesThroughALostConnectionAndCarriesBulkyDatagrams() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let (ana, ben) = try await friends(on: net, boards)
        let arrivals = ben.live.incomingChannels
        let fromAna = try await ana.live.openChannel("game", to: ben.peer)
        var iterator = arrivals.makeAsyncIterator()
        let atBen = try #require(await iterator.next())
        let inbox = Inbox(atBen)
        let routes = Mutex<[[NetworkPath.Route]]>([])
        Task {
            for await paths in fromAna.paths { routes.withLock { $0.append(paths.filter(\.isSelected).map(\.route)) } }
        }

        for sequence in 1...50 {
            try await fromAna.send(Data(String(sequence).utf8))
            try fromAna.sendDatagram(Data("tick".utf8))
            try await Task.sleep(for: .milliseconds(5))
        }
        let bulky = Data(repeating: 7, count: 8000)
        try fromAna.sendDatagram(bulky)
        #expect(try await eventually(.seconds(10)) { inbox.numbers == Array(1...50) })
        #expect(try await eventually(.seconds(10)) { inbox.datagrams.withLock { $0.filter { $0 == Data("tick".utf8) }.count } > 25 })
        #expect(try await eventually(.seconds(10)) { inbox.datagrams.withLock { $0.contains(bulky) } })
        #expect(routes.withLock { $0.first?.isEmpty == false })

        await (try await ana.network.link(to: ben.peer)).close()
        for sequence in 51...80 { try await fromAna.send(Data(String(sequence).utf8)) }
        #expect(try await eventually(.seconds(30)) { inbox.numbers == Array(1...80) })
        #expect(routes.withLock { $0.contains([]) && $0.last?.isEmpty == false })
        try await atBen.send(Data("still here".utf8))
        #expect(!inbox.isEnded)

        for node in [ana, ben] { await node.close() }
        await boards.stop()
        await net.stop()
    }

    @Test func aStrangerWithTheTicketPlaysThroughTheHostAndRidesOutALostConnection() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let (ana, ben) = try await friends(on: net, boards)
        let cleo = try await node(on: net, boards)
        let room = try await ana.live.openRoom(access: .allFriends, guestLimit: nil)
        try await until(.seconds(30)) { await ben.presence(of: ana.peer.person)?.activity?.room == room.ticket }
        let atBen = try await ben.live.join(try #require(await ben.presence(of: ana.peer.person)?.activity?.room))
        let atCleo = try await cleo.live.join(room.ticket)
        let (host, benView, cleoView) = (RoomView(room), RoomView(atBen), RoomView(atCleo))
        #expect(try await eventually(.seconds(10)) { cleoView.seated == [ana.peer, ben.peer, cleo.peer] })
        #expect(try await eventually(.seconds(10)) { host.members.withLock { $0.dropFirst().allSatisfy { $0.path != nil } } })

        for tick in 1...20 {
            try atCleo.sendDatagram(Data(text: "tick \(tick)"), to: .everyone)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await eventually(.seconds(10)) { benView.heard(by: cleo.peer).count > 10 && host.heard(by: cleo.peer).count > 10 })

        await (try await ana.network.link(to: cleo.peer)).close()
        for number in 1...30 { try await atCleo.send(Data(text: String(number)), to: .everyone) }
        #expect(try await eventually(.seconds(30)) { benView.said(by: cleo.peer) == (1...30).map(String.init) })
        #expect(try await eventually(.seconds(10)) { host.seated == [ana.peer, ben.peer, cleo.peer] && !host.isAway(cleo.peer) })

        await room.close()
        #expect(await atBen.ended() == .closed)
        #expect(await atCleo.ended() == .closed)
        for node in [ana, ben, cleo] { await node.close() }
        await boards.stop()
        await net.stop()
    }
}
