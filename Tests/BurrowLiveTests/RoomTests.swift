import BurrowCore
@testable import BurrowLive
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

final class RoomView: Sendable {
    let room: any Room
    let messages = Mutex<[RoomPacket]>([])
    let datagrams = Mutex<[RoomPacket]>([])
    let members = Mutex<[RoomMember]>([])

    init(_ room: any Room) {
        self.room = room
        let (messages, datagrams, members) = (room.messages, room.datagrams, room.members)
        Task { for await packet in messages { self.messages.withLock { $0.append(packet) } } }
        Task { for await packet in datagrams { self.datagrams.withLock { $0.append(packet) } } }
        Task { for await list in members { self.members.withLock { $0 = list } } }
    }

    func said(by peer: PeerDevice) -> [String] {
        messages.withLock { $0.filter { $0.from == peer }.map { String(decoding: $0.bytes, as: UTF8.self) } }
    }

    func heard(by peer: PeerDevice) -> [String] {
        datagrams.withLock { $0.filter { $0.from == peer }.map { String(decoding: $0.bytes, as: UTF8.self) } }
    }

    var seated: [PeerDevice] { members.withLock { $0.map(\.peer) } }

    func isAway(_ peer: PeerDevice) -> Bool {
        members.withLock { $0.first { $0.peer == peer }?.isAway ?? false }
    }
}

extension Data {
    init(text: String) {
        self.init(text.utf8)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct RoomTests {
    @Test func guestsWithTheTicketTalkThroughTheHostToOneMemberOrEveryone() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        try await world.befriend(ana, ben)
        let room = try await ana.live.openRoom(access: .inviteOnly, guestLimit: nil)
        let atBen = try await ben.live.join(room.ticket)
        let atCleo = try await cleo.live.join(room.ticket)
        let (host, benView, cleoView) = (RoomView(room), RoomView(atBen), RoomView(atCleo))
        let everyone = [ana.peer, ben.peer, cleo.peer]
        #expect(try await eventually { host.seated == everyone && benView.seated == everyone && cleoView.seated == everyone })
        #expect(atBen.host == ana.peer && atBen.id == room.id)

        try await atBen.send(Data(text: "hello all"), to: .everyone)
        try await atCleo.send(Data(text: "just ben"), to: .member(ben.peer))
        try await room.send(Data(text: "from the host"), to: .member(cleo.peer))
        try atCleo.sendDatagram(Data(text: "tick"), to: .everyone)
        try room.sendDatagram(Data(text: "tock"), to: .everyone)
        #expect(try await eventually { host.said(by: ben.peer) == ["hello all"] && cleoView.said(by: ben.peer) == ["hello all"] })
        #expect(try await eventually { benView.said(by: cleo.peer) == ["just ben"] && cleoView.said(by: ana.peer) == ["from the host"] })
        #expect(try await eventually { host.heard(by: cleo.peer) == ["tick"] && benView.heard(by: cleo.peer) == ["tick"] })
        #expect(try await eventually { benView.heard(by: ana.peer) == ["tock"] && cleoView.heard(by: ana.peer) == ["tock"] })
        #expect(host.said(by: cleo.peer).isEmpty && benView.said(by: ana.peer).isEmpty && cleoView.heard(by: cleo.peer).isEmpty)

        await atBen.block(cleo.peer)
        try atCleo.sendDatagram(Data(text: "blocked"), to: .everyone)
        #expect(try await eventually { host.heard(by: cleo.peer) == ["tick", "blocked"] })
        #expect(benView.heard(by: cleo.peer) == ["tick"])

        await atBen.leave()
        #expect(await atBen.ended() == .left)
        #expect(try await eventually { host.seated == [ana.peer, cleo.peer] && cleoView.seated == [ana.peer, cleo.peer] })
        await room.close()
        #expect(await atCleo.ended() == .closed)
    }

    @Test func theLimitRemovingAndANewTicketDecideWhoGetsIn() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        let room = try await ana.live.openRoom(access: .inviteOnly, guestLimit: 1)
        let atBen = try await ben.live.join(room.ticket)
        await #expect(throws: BurrowError.full) { try await cleo.live.join(room.ticket) }

        await room.remove(ben.peer)
        #expect(await atBen.ended() == .removed)
        await #expect(throws: BurrowError.notAllowed) { try await ben.live.join(room.ticket) }

        let old = room.ticket
        try await room.setGuestLimit(2)
        let atCleo = try await cleo.live.join(old)
        let fresh = try await room.renewTicket()
        #expect(fresh != old)
        let dan = try await world.person(named: "Dan")
        await #expect(throws: BurrowError.notAllowed) { try await dan.live.join(old) }
        let atDan = try await dan.live.join(fresh)
        let host = RoomView(room)
        try await atCleo.send(Data(text: "still here"), to: .member(ana.peer))
        try await atDan.send(Data(text: "new here"), to: .member(ana.peer))
        #expect(try await eventually { host.said(by: cleo.peer) == ["still here"] && host.said(by: dan.peer) == ["new here"] })
    }

    @Test func aDroppedGuestIsAwayAndKeepsItsPlaceWithinTheGrace() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        let room = try await ana.live.openRoom(access: .inviteOnly, guestLimit: 2)
        let atBen = try await ben.live.join(room.ticket)
        let host = RoomView(room)
        let benView = RoomView(atBen)
        #expect(try await eventually { host.seated == [ana.peer, ben.peer] })

        await ben.setOnline(false)
        #expect(try await eventually { host.isAway(ben.peer) })
        try await room.send(Data(text: "while away"), to: .everyone)
        let atCleo = try await cleo.live.join(room.ticket)
        await ben.setOnline(true)
        #expect(try await eventually { !host.isAway(ben.peer) && host.seated == [ana.peer, ben.peer, cleo.peer] })
        #expect(try await eventually { benView.said(by: ana.peer) == ["while away"] })
        try await atBen.send(Data(text: "back"), to: .everyone)
        let cleoView = RoomView(atCleo)
        #expect(try await eventually { cleoView.said(by: ben.peer) == ["back"] })
    }

    @Test func aGuestAwayPastTheGraceLosesItsPlace() async throws {
        let world = World.live(timing: LiveTiming(grace: .milliseconds(400), firstRetry: .milliseconds(50), longestRetry: .milliseconds(100)))
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let room = try await ana.live.openRoom(access: .inviteOnly, guestLimit: 1)
        let atBen = try await ben.live.join(room.ticket)
        let host = RoomView(room)
        #expect(try await eventually { host.seated == [ana.peer, ben.peer] })
        await ben.setOnline(false)
        #expect(await atBen.ended() == .unreachable)
        #expect(try await eventually { host.seated == [ana.peer] })
    }

    @Test func friendsSeeTheTicketOfAnAllFriendsRoomInTheActivity() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let room = try await ana.live.openRoom(access: .allFriends, guestLimit: nil)
        #expect(try await eventually { await ben.presence(of: ana.peer.person)?.activity?.room == room.ticket })
        let atBen = try await ben.live.join(try #require(await ben.presence(of: ana.peer.person)?.activity?.room))
        #expect(atBen.host == ana.peer)

        try await room.setAccess(.inviteOnly)
        #expect(try await eventually { await ben.presence(of: ana.peer.person)?.activity?.room == nil })
        try await room.setAccess(.allFriends)
        let renewed = try await room.renewTicket()
        #expect(try await eventually { await ben.presence(of: ana.peer.person)?.activity?.room == renewed })
        await room.close()
        #expect(try await eventually { await ben.presence(of: ana.peer.person)?.activity?.room == nil })
    }
}
