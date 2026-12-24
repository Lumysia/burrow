import BurrowCore
@testable import BurrowLive
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

final class Listings: Sendable {
    let latest = Mutex<[PublicRoom]>([])
    private let over = Mutex(false)

    init(_ stream: AsyncStream<[PublicRoom]>) {
        Task {
            for await rooms in stream { self.latest.withLock { $0 = rooms } }
            self.over.withLock { $0 = true }
        }
    }

    var isOver: Bool { over.withLock { $0 } }

    var rooms: [PublicRoom] { latest.withLock { $0 } }
}

extension PublicRooms {
    static func current(_ topics: [RoomTopic], on area: LiveArea) async -> [PublicRoom] {
        await rooms(in: topics, on: area.publicRooms.board)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct PublicRoomTests {
    let kart = RoomTopic(bytes: Data(text: "kart"))

    @Test func strangersFindTheRoomAndGetInOnlyWhenTheHostSaysYes() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        let live: any Live = ana.live
        let room = try await live.openPublicRoom(topics: [kart], details: Data(text: "v1.2"), guestLimit: 2)
        let listed = try #require(await PublicRooms.current([kart, RoomTopic(bytes: Data(text: "chess"))], on: ben.live).first)
        #expect(listed.id == room.id && listed.details == Data(text: "v1.2") && listed.guests == 0 && listed.guestLimit == 2 && listed.topics == [kart])

        var requests = room.requests.makeAsyncIterator()
        let joining = Task { try await ben.live.join(listed) }
        let request = try #require(await requests.next())
        #expect(request.guest.person != ben.peer.person)
        try await room.approve(request)
        let atBen = try await joining.value
        #expect(atBen.host.person != ana.peer.person)
        let (host, benView) = (RoomView(room), RoomView(atBen))
        #expect(try await eventually { benView.seated == [atBen.host, request.guest] })
        try await atBen.send(Data(text: "hi"), to: .everyone)
        try room.sendDatagram(Data(text: "go"), to: .member(request.guest))
        #expect(try await eventually { host.said(by: request.guest) == ["hi"] && benView.heard(by: atBen.host) == ["go"] })
        #expect(try await eventually { await PublicRooms.current([kart], on: cleo.live).first?.guests == 1 })

        let asking = Task { try await cleo.live.join(listed) }
        await room.deny(try #require(await requests.next()))
        await #expect(throws: BurrowError.notAllowed) { try await asking.value }

        try await room.update(details: Data(text: "v1.3"))
        #expect(await PublicRooms.current([kart], on: cleo.live).first?.details == Data(text: "v1.3"))
        await room.remove(request.guest)
        #expect(await atBen.ended() == .removed)
        await room.close()
        #expect(await PublicRooms.current([kart], on: cleo.live).isEmpty)
    }

    @Test func closingEndsTheListsOfRooms() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        _ = try await ana.live.openPublicRoom(topics: [kart], details: Data(), guestLimit: 1)
        let shown = Listings(ana.live.publicRooms(in: [kart]))
        try await until { shown.rooms.count == 1 }
        #expect(!shown.isOver)
        await ana.live.close()
        let late = Listings(ana.live.publicRooms(in: [kart]))
        try await until { shown.isOver && late.isOver }
    }

    @Test func anUpdateReturnsOnlyOnceTheListShowsItThoughAPostWasStillGoingOut() async throws {
        let board = MemoryRoomBoard()
        let world = World.live(strangers: .memory(board: board))
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let room = try await ana.live.openPublicRoom(topics: [kart], details: Data(), guestLimit: 1)
        board.hold()
        let first = Task { try await room.update(details: Data(text: "one")) }
        try await until { board.held == 1 }
        let second = Task {
            try await room.update(details: Data(text: "two"))
            return await PublicRooms.current([kart], on: ben.live).first?.details
        }
        try await Task.sleep(for: .milliseconds(100))
        board.release()
        #expect(try await second.value == Data(text: "two"))
        try await first.value
        await room.close()
    }

    @Test func anAnnouncementOfSomeoneElsesRoomIsNotListed() async throws {
        let board = MemoryRoomBoard()
        let world = World.live(strangers: .memory(board: board))
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let room = try await ana.live.openPublicRoom(topics: [kart], details: Data(text: "Ana's"), guestLimit: nil)
        let real = try #require(await PublicRooms.current([kart], on: ben.live).first)
        let host = PeerDevice(person: .random(), device: .random())
        for ticket in [RoomTicketContent(room: room.id, host: host, address: nil).ticket, real.ticket] {
            let notice = RoomNotice(ticket: ticket.bytes, details: Data(text: "taken over"), guests: 0, limit: nil)
            try await board.announce(Wire.encode(notice), room: room.id.description, topics: [kart.bytes], author: Randomness.bytes(32), until: .now.addingTimeInterval(300))
        }
        #expect(await PublicRooms.current([kart], on: ben.live) == [real])
        await room.close()
    }

    @Test func theListFollowsTheRoomAndApprovalStopsAtTheLimit() async throws {
        let world = World.live(timing: LiveTiming(listing: .milliseconds(50)))
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        let listings = Listings(ben.live.publicRooms(in: [kart]))
        let room = try await ana.live.openPublicRoom(topics: [kart], details: Data(), guestLimit: 1)
        await #expect(throws: BurrowError.tooLarge(limit: Limits.roomDetailsBytes)) { try await room.update(details: Data(count: Limits.roomDetailsBytes + 1)) }
        let listed = try #require(await PublicRooms.current([kart], on: ben.live).first)
        var requests = room.requests.makeAsyncIterator()
        let benJoins = Task { try await ben.live.join(listed) }
        let cleoJoins = Task { try await cleo.live.join(listed) }
        let first = try #require(await requests.next())
        let second = try #require(await requests.next())
        try await room.approve(first)
        await #expect(throws: BurrowError.full) { try await room.approve(second) }
        await room.deny(second)
        let joined = await [benJoins.result, cleoJoins.result].filter { (try? $0.get()) != nil }
        #expect(joined.count == 1)
        #expect(try await eventually { listings.rooms.map(\.guests) == [1] })
        await room.close()
        #expect(try await eventually { listings.rooms.isEmpty })
    }
}
