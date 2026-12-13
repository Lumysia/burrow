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

enum Records {
    static func apply(_ change: RecordChange, at dot: Dot, time: HybridTime, in slot: RecordSlot, sameAuthor: Set<DeviceID>?, _ db: Database) throws {
        let ownDot = { (dot: Dot) in sameAuthor?.contains(dot.device) ?? true }
        switch change {
        case .set(let key, let value, let replaces):
            try retire(replaces.filter(ownDot), in: slot, db)
            guard try !consumeSuperseded(dot, in: slot, db) else { return }
            try insert(item: key, dot: dot, time: time, value: value, in: slot, db)
        case .insert(let element):
            guard try !consumeSuperseded(dot, in: slot, db) else { return }
            try insert(item: element, dot: dot, time: nil, value: nil, in: slot, db)
        case .remove(_, let observed):
            try retire(observed.filter(ownDot), in: slot, db)
        case .setOwn(let value):
            let current = try Int64.fetchOne(db, sql: "SELECT sequence FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND item = ?", arguments: slot.arguments + [dot.device.bytes])
            guard current.map({ UInt64($0) < dot.sequence }) ?? true else { return }
            try db.execute(sql: "DELETE FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND item = ?", arguments: slot.arguments + [dot.device.bytes])
            try insert(item: dot.device.bytes, dot: dot, time: nil, value: value, in: slot, db)
        case .raise(let key, let target):
            let row = try Row.fetchOne(db, sql: "SELECT number FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND item = ?", arguments: slot.arguments + [key])
            let current = (row?["number"] as Data?).map(number) ?? 0
            guard row == nil || target > current else { return }
            try db.execute(sql: "DELETE FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND item = ?", arguments: slot.arguments + [key])
            try db.execute(sql: "INSERT INTO sync_values (kind, rule, scope, person, item, device, sequence, number) VALUES (?, ?, ?, ?, ?, ?, ?, ?)", arguments: slot.arguments + [key, dot.device.bytes, Int64(clamping: dot.sequence), bytes(target)])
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

    private static func insert(item: Data, dot: Dot, time: HybridTime?, value: Data?, in slot: RecordSlot, _ db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO sync_values (kind, rule, scope, person, item, device, sequence, time, value) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", arguments: slot.arguments + [
            item, dot.device.bytes, Int64(clamping: dot.sequence), try time.map { try Wire.encode($0) }, value,
        ])
    }

    private static func retire(_ dots: [Dot], in slot: RecordSlot, _ db: Database) throws {
        for dot in dots {
            try db.execute(sql: "DELETE FROM sync_values WHERE kind = ? AND rule = ? AND scope = ? AND person = ? AND device = ? AND sequence = ?", arguments: slot.arguments + [dot.device.bytes, Int64(clamping: dot.sequence)])
            if db.changesCount == 0 {
                try db.execute(sql: "INSERT OR IGNORE INTO sync_superseded (kind, rule, scope, device, sequence) VALUES (?, ?, ?, ?, ?)", arguments: [slot.kind.rawValue, slot.rule.rawValue, slot.scope.key, dot.device.bytes, Int64(clamping: dot.sequence)])
            }
        }
    }

    private static func consumeSuperseded(_ dot: Dot, in slot: RecordSlot, _ db: Database) throws -> Bool {
        try db.execute(sql: "DELETE FROM sync_superseded WHERE kind = ? AND rule = ? AND scope = ? AND device = ? AND sequence = ?", arguments: [slot.kind.rawValue, slot.rule.rawValue, slot.scope.key, dot.device.bytes, Int64(clamping: dot.sequence)])
        return db.changesCount > 0
    }

    private static func number(_ data: Data) -> UInt64 {
        data.reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func bytes(_ number: UInt64) -> Data {
        withUnsafeBytes(of: number.bigEndian) { Data($0) }
    }
}
