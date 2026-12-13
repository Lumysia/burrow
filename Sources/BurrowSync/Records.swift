import BurrowCore
import Foundation
import GRDB

struct RecordSlot: Hashable, Sendable {
    let kind: KindName
    let rule: MergeRule
    let scope: LogScope
    let person: PersonID

    var arguments: StatementArguments { [kind.rawValue, rule.rawValue, scope.key, person.bytes] }
}

struct Placement: Sendable {
    let dot: Dot
    let time: HybridTime
    let isCopy: Bool
}

struct RecordRow: Sendable {
    let item: Data
    let dot: Dot
    let time: HybridTime
    let value: Data?
    let number: UInt64?
}

enum Records {
    static func apply(_ change: RecordChange, at placement: Placement, in slot: RecordSlot, sameAuthor: Set<DeviceID>?, _ db: Database) throws {
        let ownDot = { (dot: Dot) in sameAuthor?.contains(dot.device) ?? true }
        let dot = placement.dot
        let time = placement.time
        switch change {
        case .set(let key, let value, let replaces):
            try retire(replaces.filter(ownDot), keepingTombstones: placement.isCopy, in: slot, db)
            guard try !isRetired(dot, consuming: !placement.isCopy, in: slot, db) else { return }
            try insert(item: key, dot: dot, time: time, value: value, in: slot, db)
        case .insert(let element):
            guard try !isRetired(dot, consuming: !placement.isCopy, in: slot, db) else { return }
            try insert(item: element, dot: dot, time: time, value: nil, in: slot, db)
        case .remove(_, let observed):
            try retire(observed.filter(ownDot), keepingTombstones: placement.isCopy, in: slot, db)
        case .setOwn(let value):
            let current = try Int64.fetchOne(db, sql: "SELECT sequence FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND item = ?", arguments: slot.arguments + [dot.device.bytes])
            guard current.map({ UInt64($0) < dot.sequence }) ?? true else { return }
            try db.execute(sql: "DELETE FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND item = ?", arguments: slot.arguments + [dot.device.bytes])
            try insert(item: dot.device.bytes, dot: dot, time: time, value: value, in: slot, db)
        case .raise(let key, let target):
            let row = try Row.fetchOne(db, sql: "SELECT number FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND item = ?", arguments: slot.arguments + [key])
            let current = (row?["number"] as Data?).map(number) ?? 0
            guard row == nil || target > current else { return }
            try db.execute(sql: "DELETE FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND item = ?", arguments: slot.arguments + [key])
            try db.execute(sql: "INSERT INTO sync_values (kind, rule, scope, person, item, device, sequence, time, number) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", arguments: slot.arguments + [key, dot.device.bytes, Int64(clamping: dot.sequence), try Wire.encode(time), bytes(target)])
        }
    }

    static func dots(of item: Data, in slot: RecordSlot, _ db: Database) throws -> [Dot] {
        try Row.fetchAll(db, sql: "SELECT device, sequence FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND item = ? ORDER BY device, sequence", arguments: slot.arguments + [item])
            .compactMap { row in (try? DeviceID(bytes: row["device"])).map { Dot(device: $0, sequence: UInt64(row["sequence"] as Int64)) } }
    }

    static func isEmpty(_ slot: RecordSlot, _ db: Database) throws -> Bool {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ?", arguments: slot.arguments) == 0
    }

    static func state(of slot: RecordSlot, _ db: Database) throws -> RecordState {
        let rows = try Row.fetchAll(db, sql: "SELECT item, device, time, value, number FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ?", arguments: slot.arguments)
        switch slot.rule {
        case .latestPerKey:
            var winners: [Data: (time: HybridTime, value: Data?)] = [:]
            for row in rows {
                guard let time = (row["time"] as Data?).flatMap({ try? Wire.decode(HybridTime.self, from: $0, limit: 256) }) else { continue }
                let item: Data = row["item"]
                if let winner = winners[item], winner.time > time { continue }
                winners[item] = (time, row["value"])
            }
            return .latest(winners.compactMapValues(\.value))
        case .addRemoveSet, .growOnlySet:
            return .set(Set(rows.map { $0["item"] as Data }))
        case .perDevice:
            return .perDevice(Dictionary(rows.compactMap { row in
                guard let device = try? DeviceID(bytes: row["device"]), let value = row["value"] as Data? else { return nil }
                return (device, value)
            }, uniquingKeysWith: { first, _ in first }))
        case .maximum:
            return .maximum(Dictionary(rows.compactMap { row in (row["number"] as Data?).map { (row["item"] as Data, number($0)) } }, uniquingKeysWith: max))
        }
    }

    static func rows(of slot: RecordSlot, _ db: Database) throws -> [RecordRow] {
        try Row.fetchAll(db, sql: "SELECT item, device, sequence, time, value, number FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? ORDER BY item, device, sequence", arguments: slot.arguments).compactMap { row in
            guard let device = try? DeviceID(bytes: row["device"]),
                  let time = (row["time"] as Data?).flatMap({ try? Wire.decode(HybridTime.self, from: $0, limit: 256) })
            else { return nil }
            return RecordRow(item: row["item"], dot: Dot(device: device, sequence: UInt64(row["sequence"] as Int64)), time: time, value: row["value"], number: (row["number"] as Data?).map(number))
        }
    }

    private static func insert(item: Data, dot: Dot, time: HybridTime, value: Data?, in slot: RecordSlot, _ db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO sync_values (kind, rule, scope, person, item, device, sequence, time, value) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", arguments: slot.arguments + [
            item, dot.device.bytes, Int64(clamping: dot.sequence), try Wire.encode(time), value,
        ])
    }

    private static func retire(_ dots: [Dot], keepingTombstones: Bool, in slot: RecordSlot, _ db: Database) throws {
        for dot in dots {
            try db.execute(sql: "DELETE FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND device = ? AND sequence = ?", arguments: slot.arguments + [dot.device.bytes, Int64(clamping: dot.sequence)])
            let removed = db.changesCount > 0
            let applied = try isApplied(dot, in: slot.scope, db)
            guard keepingTombstones || !removed && !applied else { continue }
            try db.execute(sql: "INSERT OR IGNORE INTO sync_superseded (kind, rule, scope, device, sequence) VALUES (?, ?, ?, ?, ?)", arguments: [slot.kind.rawValue, slot.rule.rawValue, slot.scope.key, dot.device.bytes, Int64(clamping: dot.sequence)])
        }
    }

    private static func isApplied(_ dot: Dot, in scope: LogScope, _ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT applied FROM sync_entries WHERE scope = ? AND author = ? AND sequence = ?", arguments: [scope.key, dot.device.bytes, Int64(clamping: dot.sequence)]) ?? false
    }

    private static func isRetired(_ dot: Dot, consuming: Bool, in slot: RecordSlot, _ db: Database) throws -> Bool {
        let arguments: StatementArguments = [slot.kind.rawValue, slot.rule.rawValue, slot.scope.key, dot.device.bytes, Int64(clamping: dot.sequence)]
        guard consuming else {
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_superseded WHERE kind = ? AND rule = ? AND scope = ? AND device = ? AND sequence = ?", arguments: arguments) ?? 0 > 0
        }
        try db.execute(sql: "DELETE FROM sync_superseded WHERE kind = ? AND rule = ? AND scope = ? AND device = ? AND sequence = ?", arguments: arguments)
        return db.changesCount > 0
    }

    private static func number(_ data: Data) -> UInt64 {
        data.reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func bytes(_ number: UInt64) -> Data {
        withUnsafeBytes(of: number.bigEndian) { Data($0) }
    }
}
