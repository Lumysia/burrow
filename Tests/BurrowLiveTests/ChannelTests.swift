import BurrowCore
@testable import BurrowLive
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

final class Inbox: Sendable {
    let messages = Mutex<[Data]>([])
    let datagrams = Mutex<[Data]>([])
    let ended = Mutex<(any Error)??>(nil)

    init(_ channel: any Channel) {
        Task {
            for await datagram in channel.datagrams { self.datagrams.withLock { $0.append(datagram) } }
        }
        Task {
            do {
                for try await message in channel.messages { self.messages.withLock { $0.append(message) } }
                self.ended.withLock { $0 = .some(nil) }
            } catch {
                self.ended.withLock { $0 = .some(error) }
            }
        }
    }

    var numbers: [Int] { messages.withLock { $0.compactMap { Int(String(decoding: $0, as: UTF8.self)) } } }
    var isEnded: Bool { ended.withLock { $0 != nil } }
    var endedWithError: Bool { ended.withLock { $0.flatMap { $0 } != nil } }
}

func numbered(_ range: ClosedRange<Int>) -> [Data] {
    range.map { Data(String($0).utf8) }
}

@Suite(.timeLimit(.minutes(1)))
struct ChannelTests {
    @Test func aFriendOpensANamedChannelThatCarriesBothWays() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let arrivals = ben.live.incomingChannels
        let fromAna = try await ana.live.openChannel("game", to: ben.peer)
        var iterator = arrivals.makeAsyncIterator()
        let atBen = try #require(await iterator.next())
        #expect(atBen.name == "game")
        #expect(atBen.peer == ana.peer)
        let benInbox = Inbox(atBen)
        let anaInbox = Inbox(fromAna)

        for message in numbered(1...100) { try await fromAna.send(message) }
        for message in numbered(1...10) { try await atBen.send(message) }
        try fromAna.sendDatagram(Data("ping".utf8))
        try atBen.sendDatagram(Data("pong".utf8))
        #expect(try await eventually { benInbox.numbers == Array(1...100) })
        #expect(try await eventually { anaInbox.numbers == Array(1...10) })
        #expect(try await eventually { benInbox.datagrams.withLock { $0 } == [Data("ping".utf8)] })
        #expect(try await eventually { anaInbox.datagrams.withLock { $0 } == [Data("pong".utf8)] })

        await fromAna.close()
        #expect(try await eventually { benInbox.isEnded && !benInbox.endedWithError })
        await #expect(throws: ChannelError.closed) { try await fromAna.send(Data()) }
    }

    @Test func onlyOwnDevicesAndFriendsGetAChannel() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let cleo = try await world.person(named: "Cleo")
        _ = try await cleo.network.link(to: ana.peer)
        await #expect(throws: BurrowError.notAllowed) { try await cleo.live.openChannel("game", to: ana.peer) }
        await #expect(throws: BurrowError.notAllowed) { try await ana.live.openChannel("game", to: cleo.peer) }
        let own = try await tablet.live.openChannel("sync-ui", to: ana.peer)
        #expect(own.peer == ana.peer)
    }

    @Test func aLostLinkComesBackWithEveryMessageOnceAndInOrder() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let arrivals = ben.live.incomingChannels
        let fromAna = try await ana.live.openChannel("game", to: ben.peer)
        var iterator = arrivals.makeAsyncIterator()
        let atBen = try #require(await iterator.next())
        let benInbox = Inbox(atBen)
        let anaInbox = Inbox(fromAna)
        for message in numbered(1...40) { try await fromAna.send(message) }
        #expect(try await eventually { benInbox.numbers.count == 40 })

        await ben.setOnline(false)
        for message in numbered(41...80) { try await fromAna.send(message) }
        try fromAna.sendDatagram(Data("lost".utf8))
        try await Task.sleep(for: .milliseconds(300))
        await ben.setOnline(true)

        #expect(try await eventually { benInbox.numbers == Array(1...80) })
        for message in numbered(1...5) { try await atBen.send(message) }
        #expect(try await eventually { anaInbox.numbers == Array(1...5) })
        try fromAna.sendDatagram(Data("back".utf8))
        #expect(try await eventually { benInbox.datagrams.withLock { $0 } == [Data("back".utf8)] })
        #expect(!benInbox.isEnded && !anaInbox.isEnded)
    }

    @Test func aLinkThatStaysAwayPastTheGraceEndsTheChannelOnBothSides() async throws {
        let world = World.live(timing: LiveTiming(grace: .milliseconds(400), firstRetry: .milliseconds(50), longestRetry: .milliseconds(100)))
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let arrivals = ben.live.incomingChannels
        let fromAna = try await ana.live.openChannel("game", to: ben.peer)
        var iterator = arrivals.makeAsyncIterator()
        let atBen = try #require(await iterator.next())
        let benInbox = Inbox(atBen)
        let anaInbox = Inbox(fromAna)

        await ben.setOnline(false)
        #expect(try await eventually { anaInbox.endedWithError && benInbox.endedWithError })
        await ben.setOnline(true)
        await #expect(throws: ChannelError.closed) { try await fromAna.send(Data()) }
    }

    @Test func endingTheFriendshipClosesTheirChannels() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let fromAna = try await ana.live.openChannel("game", to: ben.peer)
        let anaInbox = Inbox(fromAna)
        try await ben.area.remove(ana.peer.person)
        #expect(try await eventually { anaInbox.isEnded })
    }

    @Test func twoLargeMessagesInARowBothArrive() async throws {
        let world = World.live()
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        var arrivals = ben.live.incomingChannels.makeAsyncIterator()
        let sender = try await ana.live.openChannel("data", to: ben.peer)
        let inbox = Inbox(try #require(await arrivals.next()))
        let data = Data(repeating: 65, count: 9 << 20)
        let sending = Task { try await sender.send(data); try await sender.send(data) }
        defer { sending.cancel() }
        try await until { inbox.messages.withLock { $0.count == 2 } }
        try await sending.value
        await sender.close()
    }
}
