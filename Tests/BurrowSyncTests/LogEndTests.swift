import BurrowCore
import BurrowTestSupport
import Foundation
import Testing
@testable import BurrowSync

extension SyncEngine {
    fileprivate func markPruned(_ ranges: [ClosedRange<UInt64>], before: [Digest]? = nil, in scope: LogScope) throws {
        _ = try database { try write(.pruned(ranges, before: before), to: scope, basis: nil, $0) }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct LogEndTests {
    let world = World()
    let note = MessageKind<String>("note", version: 1, maximumBytes: 1024)

    func leaving(after count: Int) async throws -> (ana: Device, ben: Device, scope: LogScope, entries: [SignedEntry]) {
        let (first, second) = (world.person(), world.person())
        let (ana, ben) = (try await world.device(of: first), try await world.device(of: second))
        for device in [ana, ben] { try await device.data.register([note]) }
        await ben.setOnline(false)
        world.befriend(first, second)
        let scope = LogScope(.pair(second), me: first)
        for number in 1...count { _ = try await ben.engine.append(note.payload("\(number)"), to: scope) }
        return (ana, ben, scope, try await ben.held(in: scope, by: ben))
    }

    func applied(_ author: Device, at reader: Device, in scope: LogScope) async throws -> [UInt64] {
        try await reader.held(in: scope, by: author).compactMap { $0.decoded()?.sequence }
    }

    @Test func aLogThatEndedStillFillsUpToTheEntryItEndedOn() async throws {
        let (ana, ben, scope, entries) = try await leaving(after: 6)
        try await ana.deliver(Array(entries.prefix(2)))
        world.remove(ben, pinned: [scope: 0], ends: [scope: LogEnd(device: ben.peer.device, sequence: 5, head: entries[4].digest)])
        try await ana.deliver(Array(entries[2..<4]))
        #expect(try await applied(ben, at: ana, in: scope) == [1, 2])
        try await ana.deliver(Array(entries[4...]))
        #expect(try await applied(ben, at: ana, in: scope) == [1, 2, 3, 4, 5])
    }

    @Test func anEndFurtherThanWhatWasWrittenAdmitsNothingWrittenLater() async throws {
        let (ana, ben, scope, entries) = try await leaving(after: 5)
        try await ana.deliver(Array(entries.prefix(2)))
        world.remove(ben, pinned: [scope: 0], ends: [scope: LogEnd(device: ben.peer.device, sequence: 5, head: entries[1].digest)])
        try await ana.deliver(entries)
        #expect(try await applied(ben, at: ana, in: scope) == [1, 2])
    }

    @Test func whatLiesBehindAPrunedPlaceIsMissingWhenTheLogHasEnded() async throws {
        let (ana, ben, scope, _) = try await leaving(after: 5)
        try await ben.engine.markPruned([3...3], in: scope)
        let entries = try await ben.held(in: scope, by: ben)
        try #require(entries.compactMap { $0.decoded()?.sequence } == [1, 2, 4, 5, 6])
        let end = try #require(entries.last)
        world.remove(ben, pinned: [scope: 0], ends: [scope: LogEnd(device: ben.peer.device, sequence: 6, head: end.digest)])
        try await ana.deliver(entries)
        #expect(try await applied(ben, at: ana, in: scope) == [4, 5, 6])
    }

    func resigned(_ original: SignedEntry, as content: EntryContent, by device: Device) throws -> SignedEntry {
        let body = try #require(original.decoded())
        return try SignedEntry(EntryBody(scope: body.scope, author: body.author, sequence: body.sequence, previous: body.previous, basis: body.basis, time: body.time, content: content), signedBy: device.key)
    }

    @Test func aPruneNoteThatNamesTheEntryBeforeKeepsWhatLiesBehindIt() async throws {
        let (ana, ben, scope, written) = try await leaving(after: 5)
        try await ben.engine.markPruned([3...3], before: [written[1].digest], in: scope)
        let entries = try await ben.held(in: scope, by: ben)
        let end = try #require(entries.last)
        world.remove(ben, pinned: [scope: 0], ends: [scope: LogEnd(device: ben.peer.device, sequence: 6, head: end.digest)])
        try await ana.deliver([try resigned(written[1], as: .message(note.payload("other")), by: ben)])
        try await ana.deliver(entries)
        #expect(try await applied(ben, at: ana, in: scope) == [1, 2, 4, 5, 6])
        #expect(try await ana.held(in: scope, by: ben) == entries)
    }

    @Test func retentionLeavesALogThatStillLeadsBackToItsStart() async throws {
        let (ana, ben, scope, _) = try await leaving(after: 2)
        let brief = MessageKind<String>("brief", version: 1, maximumBytes: 1024, retention: .days(7))
        for device in [ana, ben] { try await device.data.register([brief]) }
        for text in ["a", "b"] { _ = try await ben.engine.append(brief.payload(text), to: scope) }
        _ = try await ben.engine.append(note.payload("last"), to: scope)
        try await ben.engine.applyRetention(now: Date(timeIntervalSince1970: 1_800_000_000 + 8 * 86_400))
        let entries = try await ben.held(in: scope, by: ben)
        try #require(entries.compactMap { $0.decoded()?.sequence } == [1, 2, 5, 6])
        let end = try #require(entries.last)
        world.remove(ben, pinned: [scope: 0], ends: [scope: LogEnd(device: ben.peer.device, sequence: 6, head: end.digest)])
        try await ana.deliver(entries)
        #expect(try await applied(ben, at: ana, in: scope) == [1, 2, 5, 6])
    }

    @Test func anotherEntryUnderANumberBeforeTheEndNeitherCountsNorStopsTheLog() async throws {
        let (ana, ben, scope, entries) = try await leaving(after: 5)
        try await ana.deliver(Array(entries.prefix(2)))
        world.remove(ben, pinned: [scope: 0], ends: [scope: LogEnd(device: ben.peer.device, sequence: 5, head: entries[4].digest)])
        try await ana.deliver([
            try resigned(entries[2], as: .message(note.payload("other")), by: ben),
            try resigned(entries[3], as: .pruned([1...2], before: nil), by: ben),
            try resigned(entries[4], as: .message(note.payload("other")), by: ben),
        ])
        #expect(try await ana.held(in: scope, by: ben) == Array(entries.prefix(2)))
        try await ana.deliver([entries[4], try resigned(entries[4], as: .message(note.payload("again")), by: ben)])
        try await ana.deliver(entries)
        #expect(try await ana.held(in: scope, by: ben) == entries)
        #expect(try await ana.engine.forkedLogs().isEmpty)
    }
}
