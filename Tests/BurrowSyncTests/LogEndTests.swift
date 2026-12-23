import BurrowCore
import BurrowTestSupport
import Foundation
import Testing
@testable import BurrowSync

extension SyncEngine {
    fileprivate func markPruned(_ ranges: [ClosedRange<UInt64>], in scope: LogScope) throws {
        _ = try database { try write(.pruned(ranges), to: scope, basis: nil, $0) }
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
}
