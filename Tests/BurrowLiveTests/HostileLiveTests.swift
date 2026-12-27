import BurrowCore
@testable import BurrowLive
import BurrowPeople
import BurrowTestSupport
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

struct RawLive {
    let channel: any Channel
    let id = Randomness.bytes(LiveFrame.idBytes)

    init(from node: World.Node, to peer: PeerDevice) async throws {
        channel = try await node.network.link(to: peer).open(LiveFrame.channel)
    }

    func send(_ frame: LiveFrame) async throws {
        try await channel.send(Wire.encode(frame))
    }

    func next() async throws -> LiveFrame? {
        for try await bytes in channel.messages { return try Wire.decode(LiveFrame.self, from: bytes, limit: LiveFrame.maximumBytes) }
        return nil
    }

    func answer(to purpose: LivePurpose, id: Data? = nil) async throws -> LiveFrame? {
        try await send(.open(id: id ?? self.id, purpose: purpose))
        return try await next()
    }
}

@Suite(.timeLimit(.minutes(1)))
struct HostileLiveTests {
    let megabyte = Data(repeating: 1, count: 1 << 20)

    func friends(timing: LiveTiming = LiveTiming()) async throws -> (World, World.Node, World.Node) {
        let world = World.live(timing: timing)
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        return (world, ana, ben)
    }

    @Test func aSenderWaitsUntilTheAppReads() async throws {
        let (_, ana, ben) = try await friends()
        var arrivals = ben.live.incomingChannels.makeAsyncIterator()
        let sender = try await ana.live.openChannel("data", to: ben.peer)
        let unread = try #require(await arrivals.next())
        let sent = Mutex(0)
        let sending = Task { [megabyte] in
            for _ in 1...40 {
                try await sender.send(megabyte)
                sent.withLock { $0 += 1 }
            }
        }
        defer { sending.cancel() }
        #expect(try await eventually { sent.withLock { $0 } >= 16 })
        try await Task.sleep(for: .milliseconds(500))
        #expect(sent.withLock { $0 } < 18)
        let inbox = Inbox(unread)
        #expect(try await eventually { inbox.messages.withLock { $0.count } == 40 })
        try await sending.value
        await sender.close()
        #expect(try await eventually { inbox.isEnded && !inbox.endedWithError })
    }

    @Test func aSenderThatIgnoresTheWindowIsCutOff() async throws {
        let (_, ana, ben) = try await friends()
        var arrivals = ben.live.incomingChannels.makeAsyncIterator()
        let raw = try await RawLive(from: ana, to: ben.peer)
        #expect(try await raw.answer(to: .app("data")) == .opened)
        let unread = try #require(await arrivals.next())
        for sequence in 1...UInt64(40) { try? await raw.send(.message(sequence, megabyte)) }
        while (try? await raw.next()) != nil {}
        let inbox = Inbox(unread)
        #expect(try await eventually { inbox.endedWithError })
        #expect(inbox.messages.withLock { $0.count } < 18)
    }

    @Test func messagesUnreadAtTheEndCanStillBeRead() async throws {
        let (_, ana, ben) = try await friends()
        var arrivals = ben.live.incomingChannels.makeAsyncIterator()
        let sender = try await ana.live.openChannel("data", to: ben.peer)
        let unread = try #require(await arrivals.next())
        for message in numbered(1...50) { try await sender.send(message) }
        await sender.close()
        let inbox = Inbox(unread)
        #expect(try await eventually { inbox.isEnded && inbox.numbers == Array(1...50) })
    }

    @Test func onePersonHoldsOnlySoManyChannels() async throws {
        let (_, ana, ben) = try await friends()
        var open: [any Channel] = []
        for _ in 1...LiveChannels.sessionsPerPerson { open.append(try await ana.live.openChannel("data", to: ben.peer)) }
        await #expect(throws: BurrowError.full) { try await ana.live.openChannel("data", to: ben.peer) }
        await open.removeLast().close()
        #expect(try await eventually { await (try? ana.live.openChannel("data", to: ben.peer)) != nil })
    }

    @Test func anOpeningWithAnOversizedNameOrIdIsRefused() async throws {
        let (_, ana, ben) = try await friends()
        #expect(try await RawLive(from: ana, to: ben.peer).answer(to: .app(String(repeating: "n", count: 2000))) == nil)
        #expect(try await RawLive(from: ana, to: ben.peer).answer(to: .app("data"), id: Data(count: 17)) == .refused)
        let name = ChannelName(String(repeating: "n", count: LiveFrame.nameBytes + 1))
        await #expect(throws: BurrowError.tooLarge(limit: LiveFrame.nameBytes)) { try await ana.live.openChannel(name, to: ben.peer) }
    }

    @Test func aStatusCanBeReplacedNearTheLimit() async throws {
        let (_, ana, ben) = try await friends()
        let board = KindDescriptor(name: "test.board", category: .status(.ownAndFriends, expiry: .seconds(600)), maximumBytes: 64 * 1024, retention: .forever)
        for node in [ana, ben] { try await node.engine.register([board]) }
        for key in ["a", "b", "c"] { try await ana.live.publish(Data(repeating: 1, count: 64 * 1024), key: key, as: board.name) }
        #expect(try await eventually { await ben.statuses(board).count == 3 })
        try await ana.live.publish(Data(repeating: 2, count: 64 * 1024), key: "a", as: board.name)
        try await ana.live.publish(Data(repeating: 3, count: 60 * 1024), key: "d", as: board.name)
        #expect(try await eventually { await ben.statuses(board).count == 4 })
        try await ana.live.publish(Data(repeating: 4, count: 64 * 1024), key: "a", as: board.name)
        #expect(try await eventually { await ben.statuses(board).contains { $0.value.first == 4 } })
    }
}

@Suite(.timeLimit(.minutes(1)))
struct HostileRoomTests {
    let megabyte = Data(repeating: 1, count: 1 << 20)

    func room(timing: LiveTiming = LiveTiming()) async throws -> (host: World.Node, guests: [World.Node], room: any FriendRoom) {
        let world = World.live(timing: timing)
        let host = try await world.person(named: "Ana")
        let guests = [try await world.person(named: "Ben"), try await world.person(named: "Cleo")]
        return (host, guests, try await host.live.openRoom(access: .inviteOnly, guestLimit: nil))
    }

    @Test func aGuestWhoDropsOffDoesNotHoldUpTheOthers() async throws {
        let (_, guests, room) = try await room()
        let gone = try await guests[0].live.join(room.ticket)
        let here = RoomView(try await guests[1].live.join(room.ticket))
        #expect(try await eventually { here.seated.count == 3 })
        await guests[0].setOnline(false)
        let sending = Task { [megabyte] in
            for _ in 1...30 { try await room.send(megabyte, to: .everyone) }
        }
        #expect(try await eventually { here.messages.withLock { $0.count } == 30 })
        try await sending.value
        #expect(try await eventually { here.seated.count == 2 })
        _ = gone
    }

    @Test func aGuestWhoStopsAnsweringIsLetGo() async throws {
        let (host, guests, room) = try await room(timing: LiveTiming(patience: .milliseconds(500)))
        let silent = try await RawLive(from: guests[0], to: host.peer)
        #expect(try await silent.answer(to: .room(ticket: room.ticket.bytes)) == .opened)
        let here = RoomView(try await guests[1].live.join(room.ticket))
        #expect(try await eventually { here.seated.count == 3 })
        let sending = Task { [megabyte] in
            for _ in 1...30 { try await room.send(megabyte, to: .everyone) }
        }
        #expect(try await eventually { here.messages.withLock { $0.count } == 30 && here.seated.count == 2 })
        try await sending.value
    }

    @Test func aHostThatDoesNotReadHoldsTheSenderBackAndStillSeesItLeave() async throws {
        let (host, guests, room) = try await room()
        let guest = try await guests[0].live.join(room.ticket)
        let seats = Mutex(0)
        let members = room.members
        let watching = Task { for await list in members { seats.withLock { $0 = list.count } } }
        defer { watching.cancel() }
        let sent = Mutex(0)
        let sending = Task { [megabyte] in
            for _ in 1...40 {
                try await guest.send(megabyte, to: .member(host.peer))
                sent.withLock { $0 += 1 }
            }
        }
        #expect(try await eventually { sent.withLock { $0 } >= 16 && seats.withLock { $0 } == 2 })
        try await Task.sleep(for: .milliseconds(500))
        #expect(sent.withLock { $0 } < 20)
        sending.cancel()
        await guest.leave()
        #expect(try await eventually { seats.withLock { $0 } == 1 })
    }

    @Test func everyoneEndsWithTheSameRosterAfterManyJoinAtOnce() async throws {
        let world = World.live()
        let host = try await world.person(named: "Ana")
        let room = try await host.live.openRoom(access: .inviteOnly, guestLimit: nil)
        var nodes: [World.Node] = []
        for index in 1...5 { nodes.append(try await world.person(named: "Guest \(index)")) }
        let views = try await withThrowingTaskGroup(of: RoomView.self) { group in
            for node in nodes { group.addTask { RoomView(try await node.live.join(room.ticket)) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(try await eventually { views.allSatisfy { $0.seated.count == 6 && $0.seated == views[0].seated } })
    }

    @Test func onlySoManyStrangersWaitForAnAnswer() async throws {
        let me = try LocalPerson.create(at: 1).person.peer
        let content = RoomTicketContent(room: .random(), host: me, address: nil)
        let host = RoomHost(content: content, access: .inviteOnly, guestLimit: 2, approving: true, hub: EventHub(), address: { nil }) { _ in }
        var outcomes: [LiveSession.Outcome] = []
        for _ in 0...RoomHost.requestLimit {
            let peer = try LocalPerson.create(at: 1).person.peer
            let session = LiveSession(id: Randomness.bytes(LiveFrame.idBytes), peer: peer, purpose: .room(ticket: content.ticket.bytes), timing: LiveTiming(), dial: nil) { _ in }
            outcomes.append(await host.admit(content.ticket, session: session))
        }
        #expect(outcomes.dropLast().allSatisfy { $0 == .accepted } && outcomes.last == .full)
    }

    @Test func aGuestDeniedBeforeItsChannelIsTakenUpStillHearsIt() async throws {
        let ana = try LocalPerson.create(at: 1).person.peer
        let ben = try LocalPerson.create(at: 1).person.peer
        let network = MemoryNetwork()
        var links = network.node(for: ana).links.makeAsyncIterator()
        let guest = try await network.node(for: ben).link(to: ana).open(LiveFrame.channel)
        var channels = try #require(await links.next()).incoming.makeAsyncIterator()
        let atHost = try #require(await channels.next())
        let content = RoomTicketContent(room: .random(), host: ana, address: nil)
        let host = RoomHost(content: content, access: .inviteOnly, guestLimit: nil, approving: true, hub: EventHub(), address: { nil }) { _ in }
        let session = LiveSession(id: Randomness.bytes(LiveFrame.idBytes), peer: ben, purpose: .room(ticket: content.ticket.bytes), timing: LiveTiming(), dial: nil) { _ in }
        #expect(await host.admit(content.ticket, session: session) == .accepted)
        var requests = host.requests.makeAsyncIterator()
        let request = try #require(await requests.next())
        let heard = Mutex<[Data]>([])
        let listening = Task {
            for try await bytes in guest.messages { heard.withLock { $0.append(bytes) } }
        }
        defer { listening.cancel() }
        let denying = Task { await host.deny(request) }
        try await Task.sleep(for: .milliseconds(100))
        _ = await session.accept(on: atHost)
        await denying.value
        let expected = try [LiveFrame.opened, .message(1, Wire.encode(RoomFrame.removed)), .end].map { try Wire.encode($0) }
        #expect(try await eventually { heard.withLock { $0 } == expected })
    }

    @Test func blockingAMemberBlocksTheirOtherDevicesToo() async throws {
        let ana = try LocalPerson.create(at: 1).person.peer
        let other = PeerDevice(person: ana.person, device: try LocalPerson.create(at: 1).person.peer.device)
        let ben = try LocalPerson.create(at: 1).person.peer
        let inbox = RoomInbox()
        inbox.block(ana)
        inbox.deliver(datagram: RoomPacket(from: other, bytes: Data([1])))
        inbox.deliver(datagram: RoomPacket(from: ben, bytes: Data([2])))
        var heard = inbox.datagrams.makeAsyncIterator()
        #expect(await heard.next()?.from == ben)
    }

    @Test func closingBurrowClosesTheIdentityOfEachJoinedRoom() async throws {
        let open = Mutex(0)
        let network = MemoryNetwork()
        let strangers = Strangers(board: MemoryRoomBoard()) { local, _, _ in
            open.withLock { $0 += 1 }
            return OneTimeNetwork(network: network.node(for: local.peer), address: nil) { open.withLock { $0 -= 1 } }
        }
        let (hosts, guests) = (PublicRooms(strangers: strangers, hub: EventHub(), timing: LiveTiming(), now: { 1 }), PublicRooms(strangers: strangers, hub: EventHub(), timing: LiveTiming(), now: { 1 }))
        let topic = RoomTopic(bytes: Data(text: "kart"))
        let room = try await hosts.open(topics: [topic], details: Data(), guestLimit: nil)
        var requests = room.requests.makeAsyncIterator()
        let listed = try #require(await PublicRooms.rooms(in: [topic], on: strangers.board).first)
        let joining = Task { try await guests.join(listed) }
        try await room.approve(try #require(await requests.next()))
        _ = try await joining.value
        #expect(open.withLock { $0 } == 2)
        await guests.close()
        #expect(open.withLock { $0 } == 1)
        await hosts.close()
        #expect(open.withLock { $0 } == 0)
    }
}
