import BurrowCore
import BurrowNetwork
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct BoardTests {
    @Test(arguments: BoardKind.allCases)
    func eachBoardAloneKeepsARecord(_ kind: BoardKind) async throws {
        let net = try await TestBoards.start()
        let writer = try await Boards.start(net.settings(only: [kind]))
        let others = try await Boards.start(net.settings(only: Set(BoardKind.allCases).subtracting([kind])))
        let slot = BoardSlot(secret: Data(repeating: 4, count: 32))
        try await writer.put(Data("where to find me".utf8), sequence: 7, at: slot)
        #expect(await writer.read(slot).records == [BoardRecord(sequence: 7, value: Data("where to find me".utf8))])
        #expect(await others.read(slot).records == [])
        #expect(await writer.read(BoardSlot(secret: Data(repeating: 5, count: 32))).records == [])
        await net.stop()
    }

    @Test func theNewestRecordComesFirstAndOversizedOnesAreRefused() async throws {
        let net = try await TestBoards.start()
        let boards = try await Boards.start(net.settings(only: [.nostr, .pkarr]))
        let slot = BoardSlot(secret: Data(repeating: 6, count: 32))
        try await boards.put(Data("old".utf8), sequence: 1, at: slot)
        try await boards.put(Data("new".utf8), sequence: 2, at: slot)
        #expect(await boards.read(slot).records.first == BoardRecord(sequence: 2, value: Data("new".utf8)))
        await #expect(throws: BoardError.tooLarge(limit: Boards.valueLimit)) {
            try await boards.put(Data(count: Boards.valueLimit + 1), sequence: 3, at: slot)
        }
        await net.stop()
    }

    @Test func withNoBoardReachableAPutFails() async throws {
        let net = try await TestBoards.start()
        let boards = try await Boards.start(net.settings(only: [.nostr]))
        await net.stop()
        await #expect(throws: BoardError.unreachable) {
            try await boards.put(Data("x".utf8), sequence: 1, at: BoardSlot(secret: Data(repeating: 1, count: 32)))
        }
    }

    @Test func aRelayThatHangsUpWhileItIsWrittenToIsAnErrorAndNotTheEndOfTheProcess() async throws {
        let relay = HangingUpRelay()
        let boards = try await Boards.start(BoardSettings(mainlineDHT: false, nostrRelays: [relay.url], pkarrRelays: []))
        for sequence in 1...20 {
            await #expect(throws: BoardError.unreachable) {
                try await boards.put(Data("x".utf8), sequence: Int64(sequence), at: BoardSlot(secret: Data(repeating: 13, count: 32)))
            }
        }
        #expect(relay.hangUps >= 20)
        relay.stop()
    }

    @Test func aRelayThatNeverAnswersHoldsUpNeitherAPutNorARead() async throws {
        let net = try await TestBoards.start()
        let boards = try await Boards.start(net.settings(only: [.nostr], withMuteRelay: true))
        let slot = BoardSlot(secret: Data(repeating: 11, count: 32))
        let start = ContinuousClock.now
        try await boards.put(Data("here".utf8), sequence: 1, at: slot)
        #expect(await boards.read(slot).records.map(\.sequence) == [1])
        #expect(await boards.read(BoardSlot(secret: Data(repeating: 12, count: 32))).records == [])
        #expect(ContinuousClock.now - start < .seconds(4))
        await net.stop()
    }

    @Test func aRelayKeepsOneConnectionForAllReadsAndWrites() async throws {
        let net = try await TestBoards.start()
        let proxy = try await TestProxy.start()
        let boards = try await Boards.start(net.settings(only: [.nostr], proxy: proxy.url))
        let slots = (1...20).map { BoardSlot(secret: Data(repeating: $0, count: 32)) }
        try await boards.put(Data("first".utf8), sequence: 1, at: slots[0])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for slot in slots { group.addTask { try await boards.put(Data("there".utf8), sequence: 2, at: slot) } }
            try await group.waitForAll()
        }
        let found = await withTaskGroup(of: [Int64].self) { group in
            for slot in slots { group.addTask { await boards.read(slot).records.map(\.sequence) } }
            return await group.reduce(into: []) { $0 += $1 }
        }
        #expect(found == Array(repeating: 2, count: slots.count))
        #expect(proxy.tunnels == 1)
        proxy.stop()
        await net.stop()
    }

    @Test func aKeptConnectionThatWentSilentIsReplaced() async throws {
        let net = try await TestBoards.start()
        let proxy = try await TestProxy.start()
        let boards = try await Boards.start(net.settings(only: [.nostr], proxy: proxy.url))
        let slot = BoardSlot(secret: Data(repeating: 12, count: 32))
        try await boards.put(Data("here".utf8), sequence: 1, at: slot)
        proxy.freeze()
        let start = ContinuousClock.now
        #expect(await boards.read(slot).records.map(\.sequence) == [1])
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(proxy.tunnels == 2)
        proxy.stop()
        await net.stop()
    }

    @Test func stoppingTheBoardServersClosesTheConnectionsTheyHaveOpen() async throws {
        let net = try await TestBoards.start()
        let nostr = try #require(TCPProbe(net.nostrRelay))
        let pkarr = try #require(TCPProbe(net.pkarrRelay))
        #expect(!nostr.isClosed(waitingSeconds: 1))
        await net.stop()
        #expect(nostr.isClosed(waitingSeconds: 3))
        #expect(pkarr.isClosed(waitingSeconds: 3))
    }

    @Test func announcementsAreListedByTopicUntilTheyExpire() async throws {
        let net = try await TestBoards.start()
        let board = try await AnnouncementBoard(relays: [net.nostrRelay], work: 8)
        let lazy = try await AnnouncementBoard(relays: [net.nostrRelay], work: 0)
        let host = Data(repeating: 9, count: 32)
        let topic = Data("game 51 v1".utf8)
        try await board.announce(Data("open room".utf8), room: "r1", topics: [topic], author: host, until: .now + 120)
        try await board.announce(Data("gone".utf8), room: "r2", topics: [topic], author: host, until: .now - 1)
        try await lazy.announce(Data("no work".utf8), room: "r3", topics: [topic], author: Data(repeating: 8, count: 32), until: .now + 120)
        while let id = await lazy.list(topic).first(where: { $0.room == "r3" })?.id, AnnouncementBoard.leadingZeroBits(id) >= 8 {
            try await Task.sleep(for: .milliseconds(1100))
            try await lazy.announce(Data("no work".utf8), room: "r3", topics: [topic], author: Data(repeating: 8, count: 32), until: .now + 120)
        }
        let listed = await board.list(topic)
        #expect(listed.map(\.room) == ["r1"])
        #expect(listed.first?.content == Data("open room".utf8))
        #expect(listed.first?.author == AnnouncementBoard.authorKey(host))
        #expect(await board.list(Data("another game".utf8)).isEmpty)
        await net.stop()
    }

    @Test func aRefreshMissedByOneRelayStillListsTheRoomOnceWithItsNewestContent() async throws {
        let first = try await TestBoards.start()
        let second = try await TestBoards.start()
        let both = try await AnnouncementBoard(relays: [first.nostrRelay, second.nostrRelay], work: 0)
        let onlyFirst = try await AnnouncementBoard(relays: [first.nostrRelay], work: 0)
        let host = Data(repeating: 7, count: 32)
        let topic = Data("game 51 v1".utf8)
        try await both.announce(Data("one player".utf8), room: "r1", topics: [topic], author: host, until: .now + 600)
        try await Task.sleep(for: .milliseconds(1100))
        try await onlyFirst.announce(Data("two players".utf8), room: "r1", topics: [topic], author: host, until: .now + 600)
        #expect(await both.list(topic).map(\.content) == [Data("two players".utf8)])
        await first.stop()
        await second.stop()
    }

    @Test func aReadTellsWhichBoardsDidNotAnswerAndWhy() async throws {
        let net = try await TestBoards.start()
        let boards = try await Boards.start(net.settings(only: [.nostr, .pkarr]))
        let slot = BoardSlot(secret: Data(repeating: 21, count: 32))
        #expect(await boards.read(slot) == BoardReading(records: []))
        await net.stop()
        let silences = await boards.read(BoardSlot(secret: Data(repeating: 22, count: 32))).silences.map(\.reason)
        #expect(silences.count == 2)
        for (silence, board) in zip(silences, ["Nostr", "pkarr"]) { #expect(silence.hasPrefix("\(board): 127.0.0.1: ") && silence.contains("refused"), "\(silence)") }
    }

    @Test func aReadAnswersOnceOneBoardHasTheRecordWithoutWaitingForASlowOne() async throws {
        let record = BoardRecord(sequence: 3, value: Data("here".utf8))
        let slow = Duration.seconds(30)
        let boards = Boards([FixedBoard(kind: .pkarr, records: [record], delay: .milliseconds(50)), FixedBoard(kind: .nostr, records: [], delay: slow)])
        let start = ContinuousClock.now
        #expect(await boards.read(BoardSlot(secret: Data(repeating: 8, count: 32))).records == [record])
        #expect(ContinuousClock.now - start < slow / 2)
    }

    @Test func aReadTakesTheNewestRecordFromBoardsThatAnswerWithinTheGrace() async throws {
        let old = BoardRecord(sequence: 3, value: Data("old".utf8))
        let new = BoardRecord(sequence: 4, value: Data("new".utf8))
        let boards = Boards([FixedBoard(kind: .pkarr, records: [old], delay: .zero), FixedBoard(kind: .nostr, records: [new], delay: .milliseconds(200))])
        #expect(await boards.read(BoardSlot(secret: Data(repeating: 9, count: 32))).records == [new, old])
    }
}

struct FixedBoard: Board {
    let kind: BoardKind
    let records: [BoardRecord]
    let delay: Duration

    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError) {}

    func get(_ slot: BoardSlot) async -> [BoardRecord] {
        try? await Task.sleep(for: delay)
        return records
    }
}
