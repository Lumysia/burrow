import BurrowCore
import Foundation
import GRDB

extension SyncEngine {
    static let replayPage = 64

    package func rebuild() async throws(BurrowError) {
        let (owners, logs) = try database { db in (try db.pendingRebuilds(), try db.logs(applied: true)) }
        let targets = projections.filter { owners.contains($0.owner) }
        guard !targets.isEmpty else { return }
        var isWhole = true
        for rank in Set(logs.map { Self.replayRank($0.scope) }).sorted() {
            var pending = logs.filter { Self.replayRank($0.scope) == rank }
            var progressed = true
            while progressed {
                var waiting: [LogKey] = []
                for log in pending {
                    guard let author = await membership.devices(in: log.scope).first(where: { $0.peer.device == log.author })?.peer.person else {
                        waiting.append(log)
                        continue
                    }
                    try replay(log, by: author, into: targets)
                }
                progressed = waiting.count < pending.count
                pending = waiting
            }
            for log in pending {
                guard let author = await membership.owner(of: log.author) else {
                    isWhole = false
                    continue
                }
                try replay(log, by: author, into: targets)
            }
        }
        try database { db in
            for projection in targets { try projection.rebuilt(db) }
            if isWhole { try db.settleRebuilds(Set(targets.map(\.owner))) }
        }
    }

    private func replay(_ log: LogKey, by author: PersonID, into targets: [any LogProjection]) throws(BurrowError) {
        var position: UInt64? = 0
        while let after = position {
            position = try database { db in
                let page = try db.page(log.scope, log.author, after: after, through: .max, limit: Self.replayPage)
                try replay(page.map(\.entry), by: author, into: targets, db)
                return page.last?.sequence
            }
        }
        try database { db in try replay(db.strays(by: log.author, in: log.scope), by: author, into: targets, db) }
    }

    private func replay(_ entries: [SignedEntry], by author: PersonID, into targets: [any LogProjection], _ db: Database) throws {
        let started = try db.joined(.own(me.peer.person), at: clock.now())
        for signed in entries {
            guard let message = signed.decoded().flatMap({ message($0, by: author, since: started) }) else { continue }
            for projection in targets { try projection.apply(message, db) }
        }
    }

    func message(_ body: EntryBody, by author: PersonID, since started: UInt64) -> LoggedMessage? {
        guard case .message(let payload) = body.content else { return nil }
        return LoggedMessage(
            scope: body.scope, dot: body.dot, author: author, time: body.time, shownTime: clock.shown(body.time), basis: body.basis, payload: payload,
            arrival: body.time.milliseconds < started ? .backfill : .live
        )
    }

    private static func replayRank(_ scope: LogScope) -> Int {
        switch scope {
        case .own, .pair: 0
        case .roster: 1
        case .group: 2
        }
    }
}
