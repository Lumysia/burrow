import BurrowCore
import BurrowSync
import Foundation
import GRDB

package final class EndBook: Sendable {
    package static let schema = Schema(owner: "people ends", statements: [
        "CREATE TABLE people_ends (device BLOB NOT NULL, scope BLOB NOT NULL, freeze INTEGER, note INTEGER, claimed INTEGER, PRIMARY KEY (device, scope))",
    ])

    let store: Store

    package init(store: Store) {
        self.store = store
    }

    package func freeze(_ device: DeviceID, in scope: LogScope, at position: UInt64) throws(BurrowError) {
        try store.writing { db in
            try db.execute(
                sql: "INSERT INTO people_ends (device, scope, freeze) VALUES (?, ?, ?) ON CONFLICT (device, scope) DO UPDATE SET freeze = excluded.freeze WHERE freeze IS NULL",
                arguments: [device.bytes, try Wire.encode(scope), Int64(position)]
            )
        }
    }

    package func raiseNote(_ device: DeviceID, in scope: LogScope, to through: UInt64) throws(BurrowError) -> Bool {
        try store.writing { db in
            try db.execute(
                sql: "INSERT INTO people_ends (device, scope, note) VALUES (?, ?, ?) ON CONFLICT (device, scope) DO UPDATE SET note = excluded.note WHERE note IS NULL OR note < excluded.note",
                arguments: [device.bytes, try Wire.encode(scope), Int64(through)]
            )
            return db.changesCount > 0
        }
    }

    package func claim(_ device: DeviceID, in scope: LogScope) throws(BurrowError) -> UInt64? {
        try store.writing { db in
            guard let end = try Self.end(device, scope, db), let freeze = end.freeze, let note = end.note, freeze > note, freeze > (end.claimed ?? 0) else { return nil }
            try db.execute(sql: "UPDATE people_ends SET claimed = ? WHERE device = ? AND scope = ?", arguments: [Int64(freeze), device.bytes, try Wire.encode(scope)])
            return freeze
        }
    }

    package func end(_ device: DeviceID, in scope: LogScope) throws(BurrowError) -> (freeze: UInt64?, note: UInt64?) {
        try store.reading { db in
            let end = try Self.end(device, scope, db)
            return (end?.freeze, end?.note)
        }
    }

    package func through(_ device: DeviceID, in scope: LogScope) throws(BurrowError) -> UInt64 {
        let end = try end(device, in: scope)
        return max(end.freeze ?? 0, end.note ?? 0)
    }

    private static func end(_ device: DeviceID, _ scope: LogScope, _ db: Database) throws -> (freeze: UInt64?, note: UInt64?, claimed: UInt64?)? {
        guard let row = try Row.fetchOne(db, sql: "SELECT freeze, note, claimed FROM people_ends WHERE device = ? AND scope = ?", arguments: [device.bytes, try Wire.encode(scope)]) else { return nil }
        return ((row["freeze"] as Int64?).map(UInt64.init), (row["note"] as Int64?).map(UInt64.init), (row["claimed"] as Int64?).map(UInt64.init))
    }
}
