import BurrowCore
import BurrowTestSupport
import Foundation
import Synchronization
import Testing
@testable import BurrowSync

@Suite(.timeLimit(.minutes(1)))
struct HostileReportsTests {
    let note = MessageKind<String>("note", version: 1, maximumBytes: 1024)

    struct Friends {
        let phone: Device
        let laptop: Device
        let rogue: Device
        let scope: LogScope
    }

    func friends() async throws -> Friends {
        let world = World()
        let (ana, mal) = (world.person(), world.person())
        world.befriend(ana, mal)
        let friends = Friends(phone: try await world.device(of: ana), laptop: try await world.device(of: ana), rogue: try await world.device(of: mal), scope: LogScope(.pair(mal), me: ana))
        for device in [friends.phone, friends.laptop, friends.rogue] { try await device.data.register([note]) }
        for device in [friends.rogue, friends.phone] { await device.engine.catchUp() }
        #expect(try await eventually { await friends.rogue.engine.sessions.values.contains { $0.session.peer == friends.phone.peer } })
        return friends
    }

    @Test func reportsOfEndlessLogsOnlyShowAsWaiting() async throws {
        let friends = try await friends()
        let endless = UInt64(Int64.max)
        let claims = [friends.laptop, friends.rogue].map { Holding(author: $0.peer.device, contiguous: endless, highest: endless) }
        #expect(try await eventually {
            await friends.rogue.engine.say(.holdings(friends.scope, claims))
            return await MainActor.run {
                guard case .fetching(_, _, .max) = friends.phone.history.overall else { return false }
                return friends.phone.history.gaps.count == 2
            }
        })
        _ = try await friends.rogue.engine.append(note.payload("still here"), to: friends.scope)
        #expect(try await eventually { try await friends.phone.engine.database { db in try db.log(friends.scope, friends.rogue.peer.device).contiguous } == 1 })
    }

    @Test func reportsAboutUnknownAuthorsAreNotKept() async throws {
        let friends = try await friends()
        for _ in 0..<4 {
            await friends.rogue.engine.say(.holdings(friends.scope, (0..<4000).map { _ in Holding(author: .random(), contiguous: 0, highest: 1) }))
        }
        _ = try await friends.rogue.engine.append(note.payload("after the flood"), to: friends.scope)
        #expect(try await eventually { try await friends.phone.engine.contiguous(in: friends.scope).contains(Dot(device: friends.rogue.peer.device, sequence: 1)) })
        let devices = Set([friends.phone, friends.laptop, friends.rogue].map(\.peer.device))
        #expect(try await Set(friends.phone.engine.contiguous(in: friends.scope).map(\.device)).isSubset(of: devices))
        _ = try await friends.phone.engine.append(note.payload("still syncing"), to: friends.scope)
        await friends.laptop.engine.catchUp()
        #expect(try await eventually { try await friends.laptop.engine.contiguous(in: friends.scope).contains(Dot(device: friends.phone.peer.device, sequence: 1)) })
    }

    @Test func reportsStoredAboutUnknownAuthorsAreForgottenOnTheNextStart() async throws {
        let friends = try await friends()
        _ = try await friends.phone.engine.append(note.payload("one"), to: friends.scope)
        let stranger = DeviceID.random()
        try await friends.phone.engine.database { db in
            try db.report(Holding(author: stranger, contiguous: 5, highest: 5), from: friends.rogue.peer.device, in: friends.scope)
        }
        let phone = try await friends.phone.restarted()
        #expect(try await eventually { try await phone.engine.contiguous(in: friends.scope).contains { $0.device == stranger } == false })
        #expect(try await phone.engine.contiguous(in: friends.scope).contains { $0.device == phone.peer.device })
    }

    @Test func aPeerThatStopsReadingHoldsUpOnlyItsOwnSession() async throws {
        let world = World()
        let (ana, ben) = (world.person(), world.person())
        world.befriend(ana, ben)
        let (phone, slow) = (try await world.device(of: ana), try await world.device(of: ben))
        try await phone.data.register([MessageKind<Data>("blob", version: 1, maximumBytes: Limits.kindBytes)])
        let scope = LogScope(.pair(ben), me: ana)
        let last: UInt64 = 24
        for _ in 0..<last {
            _ = try await phone.engine.append(AppPayload(kind: "blob", version: 1, bytes: Randomness.bytes(100_000)), to: scope)
        }
        let link = StuckLink(peer: slow.peer)
        await phone.engine.attach(link.channel, on: link)
        let wants = 40
        for _ in 0..<wants { link.channel.say(.want(scope, [])) }
        #expect(try await eventually { await phone.engine.sessions.values.contains { $0.session.isFull } })
        try await Task.sleep(for: .milliseconds(500))
        let waiting = await phone.engine.sessions.values.map(\.session.backlogBytes).max() ?? 0
        #expect(waiting <= SyncFrame.backlog + 2 * SyncFrame.sendBudget)
        link.channel.release()
        #expect(try await eventually {
            let taken = link.channel.taken()
            link.channel.say(.holdings(scope, [Holding(author: phone.peer.device, contiguous: taken, highest: taken)]))
            return taken == last
        })
    }

    @Test func aLongerPrunedRangeReplacesTheShorterOneItStartsWith() throws {
        let store = try Store.inMemory(schemas: [SyncTables.schema])
        let (scope, author) = (LogScope.own(.random()), DeviceID.random())
        try store.write { db in
            for range in [UInt64(4)...6, 4...9, 4...5] { try db.recordPruned(range, unseen: false, scope, author) }
            #expect(try db.pruned(scope, author).map(\.range) == [4...9])
        }
    }

    @Test func aFullPrunedStatementFitsOneEntry() throws {
        let last = UInt64(Int64.max)
        let expired = (0..<UInt64(SyncEngine.prunedPerNote)).reversed().map { (sequence: last - 2 * $0, previous: Suite.one.digest(.logEntryID, Data()) as Digest?) }
        let note = PruneNote.content(expired)
        guard case .pruned(let ranges, let before) = note else { return #expect(Bool(false)) }
        #expect(ranges.count == expired.count && before?.count == expired.count)
        #expect(try Wire.encode(note).count <= SignedEntry.bodyBytes)
    }
}

final class StuckLink: Link {
    let peer: PeerDevice
    let incoming = AsyncStream<any LinkChannel> { $0.finish() }
    let channel: StuckChannel

    init(peer: PeerDevice) {
        self.peer = peer
        channel = StuckChannel(peer: peer)
    }

    func open(_ name: ChannelName) async throws(ChannelError) -> any LinkChannel { channel }
    func close() async {}
}

final class StuckChannel: LinkChannel {
    let name = SyncFrame.channel
    let peer: PeerDevice
    let messages: AsyncThrowingStream<Data, any Error>
    let datagrams = AsyncStream<Data> { $0.finish() }
    let paths = AsyncStream<[NetworkPath]> { $0.finish() }
    let frames = AsyncStream<Data> { $0.finish() }
    let load: LinkLoad? = nil
    private let inbox: AsyncThrowingStream<Data, any Error>.Continuation
    private let state = Mutex<(open: Bool, waiting: [CheckedContinuation<Void, Never>], taken: UInt64)>((false, [], 0))

    init(peer: PeerDevice) {
        self.peer = peer
        (messages, inbox) = AsyncThrowingStream.makeStream()
    }

    func say(_ frame: SyncFrame) {
        if let bytes = try? Wire.encode(frame) { inbox.yield(bytes) }
    }

    func taken() -> UInt64 { state.withLock { $0.taken } }

    func release() {
        let waiting = state.withLock { state in
            state.open = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for sender in waiting { sender.resume() }
    }

    func send(_ message: Data) async throws(ChannelError) {
        await withCheckedContinuation { sender in
            let passes = state.withLock { state in
                if !state.open { state.waiting.append(sender) }
                return state.open
            }
            if passes { sender.resume() }
        }
        guard case .entries(let entries) = try? Wire.decode(SyncFrame.self, from: message, limit: SyncFrame.maximumBytes) else { return }
        let reached = entries.compactMap { $0.decoded()?.sequence }.max() ?? 0
        state.withLock { $0.taken = max($0.taken, reached) }
    }

    func sendDatagram(_ datagram: Data) throws(ChannelError) {}
    func sendFrame(_ frame: Data, within limit: Duration) async throws(ChannelError) -> Bool { false }
    func setPriority(_ priority: ChannelPriority) {}
    func close() async { inbox.finish() }
}

extension SyncEngine {
    func say(_ frame: SyncFrame) {
        for state in sessions.values { state.session.send(frame) }
    }
}
