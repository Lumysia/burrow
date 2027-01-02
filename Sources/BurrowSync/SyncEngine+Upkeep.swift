import BurrowCore
import Foundation
import GRDB

extension SyncEngine {
    package func membershipChanged() async {
        membershipVersion += 1
        for watcher in membershipWatchers.values { watcher.yield() }
        for id in Array(sessions.keys) { await rescope(id) }
        for readers in [Readers.ownAndFriends, .ownFriendsAndGroups] {
            for scope in await membership.scopes(for: readers) where scope != .own(me.peer.person) {
                try? await seed(scope, for: readers)
            }
        }
        let waiting = (try? reading { db in try db.logs(applied: false) }) ?? []
        pendingAdvances.formUnion(waiting)
        await drainAdvances()
        for (id, state) in sessions {
            sessions[id]?.sought = [:]
            for scope in state.scopes.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
                sendHoldings(of: scope, through: state.session, asking: true)
                await askForStrays(in: scope, from: state.session)
            }
        }
        for id in Array(sessions.keys) { await forwardLists(through: id) }
        await refreshHistory()
        catchUpSoon()
    }

    func catchUpSoon() {
        guard catching == nil else {
            catchAgain = true
            return
        }
        catching = Task { [weak self] in
            await self?.catchUp()
            await self?.caughtUp()
        }
    }

    private func caughtUp() {
        catching = nil
        guard catchAgain, !Task.isCancelled else { return }
        catchAgain = false
        catchUpSoon()
    }

    package func records(of kind: KindName, rule: MergeRule, in scope: LogScope, of person: PersonID) throws(BurrowError) -> RecordState {
        try reading { db in try Records.state(of: RecordSlot(kind: kind, rule: rule, scope: scope, person: person), db) }
    }

    package func contiguous(in scope: LogScope) throws(BurrowError) -> [Dot] {
        try reading { db in try db.holdings(scope).map { Dot(device: $0.author, sequence: $0.contiguous) } }
    }

    package func points(in scope: LogScope) throws(BurrowError) -> [LogPoint] {
        try reading { db in
            try db.holdings(scope).map { LogPoint(device: $0.author, sequence: $0.contiguous, head: try db.log(scope, $0.author).head) }
        }
    }

    package func ends(of devices: Set<DeviceID>, in scope: LogScope) throws(BurrowError) -> [LogEnd] {
        try database { db in
            try devices.sorted().compactMap { device in
                let position = try db.log(scope, device)
                return position.head.map { LogEnd(device: device, sequence: position.contiguous, head: $0) }
            }
        }
    }

    package func entry(_ sequence: UInt64, by device: DeviceID, in scope: LogScope) throws(BurrowError) -> SignedEntry? {
        try database { db in try db.storedEntry(scope, device, sequence)?.signed }
    }

    package func skip(_ ranges: [DeviceID: ClosedRange<UInt64>], to heads: [DeviceID: Digest] = [:], in scope: LogScope) async {
        let skipped = (try? database { db -> Bool in
            var skipped = false
            for (author, range) in ranges.sorted(by: { $0.key < $1.key }) {
                let contiguous = try db.log(scope, author).contiguous
                guard range.upperBound > contiguous else { continue }
                try db.recordPruned(max(range.lowerBound, contiguous + 1)...range.upperBound, unseen: false, scope, author)
                if range.lowerBound <= contiguous + 1 { try db.setPosition(range.upperBound, head: heads[author], scope, author) }
                pendingAdvances.insert(LogKey(scope: scope, author: author))
                skipped = true
            }
            return skipped
        }) ?? false
        guard skipped else { return }
        await drainAdvances()
        for state in sessions.values where state.scopes.contains(scope) {
            sendHoldings(of: scope, through: state.session)
        }
        await refreshHistory()
    }

    package func entry(_ dot: Dot, in scope: LogScope) throws(BurrowError) -> SignedEntry? {
        try reading { db in try db.storedEntry(scope, dot.device, dot.sequence)?.signed }
    }

    package func holders(of author: DeviceID, in scope: LogScope) throws(BurrowError) -> [DeviceID: UInt64] {
        try reading { db in try db.reports(scope, author).mapValues(\.contiguous) }
    }

    package func onlyHere() throws(BurrowError) -> [LogScope: UInt64] {
        var only: [LogScope: UInt64] = [:]
        for (scope, sequence) in try positions(of: me.peer.device) {
            let held = try holders(of: me.peer.device, in: scope).filter { $0.key != me.peer.device }.values
            let taken = handed.values.flatMap(\.values).compactMap { $0[scope]?[me.peer.device] }
            if sequence > max(held.max() ?? 0, taken.max() ?? 0) { only[scope] = sequence }
        }
        return only
    }

    package func owesReceipt(to device: DeviceID) -> Bool { owedReceipts.contains(device) }

    package func positions(of device: DeviceID) throws(BurrowError) -> [LogScope: UInt64] {
        try database { db in
            var positions: [LogScope: UInt64] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT scope, contiguous FROM sync_logs WHERE author = ?", arguments: [device.bytes]) {
                guard let scope = try? Wire.decode(LogScope.self, from: row["scope"], limit: 1024) else { continue }
                positions[scope] = UInt64(row["contiguous"] as Int64)
            }
            return positions
        }
    }

    package func authors() throws(BurrowError) -> Set<DeviceID> {
        try database { db in
            Set(try Data.fetchAll(db, sql: "SELECT DISTINCT author FROM sync_logs").compactMap { try? DeviceID(bytes: $0) })
        }
    }

    package func forkedLogs() throws(BurrowError) -> [(scope: LogScope, author: DeviceID)] {
        try database { db in
            try Row.fetchAll(db, sql: "SELECT scope, author FROM sync_logs WHERE forked = 1").compactMap { row in
                guard let scope = try? Wire.decode(LogScope.self, from: row["scope"], limit: 1024), let author = try? DeviceID(bytes: row["author"]) else { return nil }
                return (scope, author)
            }
        }
    }

    package func forks() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        forkWatchers[id] = continuation
        continuation.onTermination = { _ in Task { await self.unwatchForks(id) } }
        return stream
    }

    private func unwatchForks(_ id: UUID) {
        forkWatchers[id] = nil
    }

    package func applyRetention(now: Date) async throws(BurrowError) {
        let nowMilliseconds = now.milliseconds
        try forgetOldSenderKeys(now: nowMilliseconds)
        let scopes = try reading { db in try db.knownScopes() }
        for scope in scopes {
            let basis = await membership.basis(of: scope)
            try database { db in
                let position = try db.log(scope, me.peer.device)
                guard position.contiguous > 0 else { return }
                var expired: [(sequence: UInt64, previous: Digest?)] = []
                var after: UInt64 = 0
                while true {
                    let page = try db.page(scope, me.peer.device, after: after, through: position.contiguous, limit: SyncFrame.pageSize)
                    guard let last = page.last else { break }
                    after = last.sequence
                    for (sequence, signed) in page {
                        guard let body = signed.decoded(), case .message(let payload) = body.content,
                              case .days(let days) = registry.kinds[payload.kind]?.retention,
                              body.time.milliseconds + UInt64(max(0, days)) * 86_400_000 < nowMilliseconds
                        else { continue }
                        expired.append((sequence, body.previous))
                    }
                }
                for start in stride(from: 0, to: expired.count, by: Self.prunedPerNote) {
                    _ = try write(PruneNote.content(Array(expired[start..<min(start + Self.prunedPerNote, expired.count)])), to: scope, basis: basis, db)
                }
            }
            await spread(scope)
        }
    }

    static let prunedPerNote = 2048

    static func ranges(_ sequences: [UInt64]) -> [ClosedRange<UInt64>] {
        var ranges: [ClosedRange<UInt64>] = []
        for sequence in sequences.sorted() {
            if let last = ranges.last, last.upperBound + 1 == sequence {
                ranges[ranges.count - 1] = last.lowerBound...sequence
            } else {
                ranges.append(sequence...sequence)
            }
        }
        return ranges
    }
}
