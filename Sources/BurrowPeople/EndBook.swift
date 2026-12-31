import BurrowCore
import BurrowSync
import Foundation
import GRDB

package final class EndBook: Sendable {
    package static let schema = Schema(owner: "people ends", statements: [
        "CREATE TABLE people_ends (device BLOB NOT NULL, scope BLOB NOT NULL, freeze INTEGER, note INTEGER, claimed INTEGER, PRIMARY KEY (device, scope))",
    ])
    package static let headSchema = Schema(owner: "people end heads", statements: [
        "CREATE TABLE people_end_heads (device BLOB NOT NULL, scope BLOB NOT NULL, head BLOB NOT NULL, PRIMARY KEY (device, scope))",
    ])

    let store: Store

    package init(store: Store) {
        self.store = store
    }

    package func freeze(_ device: DeviceID, in scope: LogScope, at position: UInt64) throws(BurrowError) {
        try store.writing { db in try Self.freeze(device, in: scope, at: position, db) }
    }

    static func freeze(_ device: DeviceID, in scope: LogScope, at position: UInt64, _ db: Database) throws {
        try db.execute(
            sql: "INSERT INTO people_ends (device, scope, freeze) VALUES (?, ?, ?) ON CONFLICT (device, scope) DO UPDATE SET freeze = excluded.freeze WHERE freeze IS NULL",
            arguments: [device.bytes, try Wire.encode(scope), Int64(position)]
        )
    }

    package func raiseNote(_ device: DeviceID, in scope: LogScope, to end: LogEnd?) throws(BurrowError) -> Bool {
        try store.writing { db in try Self.raiseNote(device, in: scope, to: end, db) }
    }

    @discardableResult
    static func raiseNote(_ device: DeviceID, in scope: LogScope, to end: LogEnd?, _ db: Database) throws -> Bool {
        let scope = try Wire.encode(scope)
        try db.execute(
            sql: "INSERT INTO people_ends (device, scope, note) VALUES (?, ?, ?) ON CONFLICT (device, scope) DO UPDATE SET note = excluded.note WHERE note IS NULL OR note < excluded.note",
            arguments: [device.bytes, scope, Int64(clamping: end?.sequence ?? 0)]
        )
        guard db.changesCount > 0 else { return false }
        if let end { try db.execute(sql: "INSERT OR REPLACE INTO people_end_heads (device, scope, head) VALUES (?, ?, ?)", arguments: [device.bytes, scope, try Wire.encode(end.head)]) }
        return true
    }

    package func claim(_ device: DeviceID, in scope: LogScope) throws(BurrowError) -> UInt64? {
        try store.writing { db in
            guard let end = try Self.end(device, scope, db), let freeze = end.freeze, let note = end.note, freeze > note.sequence, freeze > (end.claimed ?? 0) else { return nil }
            try db.execute(sql: "UPDATE people_ends SET claimed = ? WHERE device = ? AND scope = ?", arguments: [Int64(freeze), device.bytes, try Wire.encode(scope)])
            return freeze
        }
    }

    package func end(_ device: DeviceID, in scope: LogScope) throws(BurrowError) -> (freeze: UInt64?, note: (sequence: UInt64, end: LogEnd?)?) {
        try store.reading { db in
            let end = try Self.end(device, scope, db)
            return (end?.freeze, end?.note)
        }
    }

    package func standing(of device: DeviceID, in scope: LogScope) throws(BurrowError) -> Standing {
        let end = try end(device, in: scope)
        return .removed(through: end.freeze ?? 0, end: end.note?.end)
    }

    private static func end(_ device: DeviceID, _ scope: LogScope, _ db: Database) throws -> (freeze: UInt64?, note: (sequence: UInt64, end: LogEnd?)?, claimed: UInt64?)? {
        guard let row = try Row.fetchOne(db, sql: "SELECT freeze, note, claimed, head FROM people_ends LEFT JOIN people_end_heads USING (device, scope) WHERE device = ? AND scope = ?", arguments: [device.bytes, try Wire.encode(scope)]) else { return nil }
        let head = (row["head"] as Data?).flatMap { try? Wire.decode(Digest.self, from: $0, limit: 1024) }
        let note = (row["note"] as Int64?).map(UInt64.init).map { sequence in (sequence, head.map { LogEnd(device: device, sequence: sequence, head: $0) }) }
        return ((row["freeze"] as Int64?).map(UInt64.init), note, (row["claimed"] as Int64?).map(UInt64.init))
    }
}
