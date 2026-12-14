import BurrowCore
import Foundation
import GRDB

extension SyncEngine {
    package func rebuild() async throws(BurrowError) {
        let (owners, logs) = try database { db in (try db.pendingRebuilds(), try db.logs(applied: true)) }
        let targets = projections.filter { owners.contains($0.owner) }
        guard !targets.isEmpty else { return }
        for log in logs.sorted(by: { Self.replayRank($0.scope) < Self.replayRank($1.scope) }) {
            guard let author = await membership.devices(in: log.scope).first(where: { $0.peer.device == log.author })?.peer.person else { continue }
            try database { db in
                let started = try db.joined(.own(me.peer.person), at: clock.now())
                for signed in try db.entries(log.scope, log.author, after: 0, through: .max) {
                    guard let body = signed.decoded(), case .message(let payload) = body.content else { continue }
                    let message = LoggedMessage(scope: body.scope, dot: body.dot, author: author, time: body.time, basis: body.basis, payload: payload, arrival: body.time.milliseconds < started ? .backfill : .live)
                    for projection in targets { try projection.apply(message, db) }
                }
            }
        }
        try database { db in
            for projection in targets { try projection.rebuilt(db) }
            try db.settleRebuilds(Set(targets.map(\.owner)))
        }
    }

    private static func replayRank(_ scope: LogScope) -> Int {
        if case .roster = scope { 0 } else { 1 }
    }
}
