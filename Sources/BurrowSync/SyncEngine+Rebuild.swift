import BurrowCore
import Foundation
import GRDB

extension SyncEngine {
    package func rebuild() async throws(BurrowError) {
        let (owners, logs) = try database { db in (try db.pendingRebuilds(), try db.logs(applied: true)) }
        let targets = projections.filter { owners.contains($0.owner) }
        guard !targets.isEmpty else { return }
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
        }
        try database { db in
            for projection in targets { try projection.rebuilt(db) }
            try db.settleRebuilds(Set(targets.map(\.owner)))
        }
    }

    private func replay(_ log: LogKey, by author: PersonID, into targets: [any LogProjection]) throws(BurrowError) {
        try database { db in
            let started = try db.joined(.own(me.peer.person), at: clock.now())
            for signed in try db.entries(log.scope, log.author, after: 0, through: .max) + db.strays(by: log.author, in: log.scope) {
                guard let body = signed.decoded(), case .message(let payload) = body.content else { continue }
                let message = LoggedMessage(scope: body.scope, dot: body.dot, author: author, time: body.time, basis: body.basis, payload: payload, arrival: body.time.milliseconds < started ? .backfill : .live)
                for projection in targets { try projection.apply(message, db) }
            }
        }
    }

    private static func replayRank(_ scope: LogScope) -> Int {
        switch scope {
        case .own, .pair: 0
        case .roster: 1
        case .group: 2
        }
    }
}
