import BurrowChats
import BurrowCore
import BurrowFriends
import BurrowSync
import Foundation
import GRDB

package struct Note: Hashable, Sendable, Codable {
    package let dot: Dot
    package let time: UInt64
    package let counter: UInt32
    package let payload: AppPayload?

    var hybridTime: HybridTime { HybridTime(milliseconds: time, counter: counter, device: dot.device) }
}

package struct NoteSheet: Hashable, Sendable, Codable {
    package var notes: [Note]
    package var acks: [Dot]

    var bytes: Data? { (try? Wire.encode(self)).flatMap { $0.count <= FindingSlot.capacity ? $0 : nil } }
}

struct NoteKey: Hashable, Sendable {
    let sequence: UInt64
    let time: UInt64
    let secret: Data

    static let kind = KindDescriptor(name: "burrow.note-key", category: .message(version: 1), maximumBytes: 32, retention: .days(30))
}

package final class NoteBook: LogProjection {
    package static let schema = Schema(owner: "carriers notes", statements: [
        "CREATE TABLE carriers_note_keys (scope BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, time INTEGER NOT NULL, secret BLOB NOT NULL, PRIMARY KEY (scope, author, sequence))",
        "CREATE TABLE carriers_notes (scope BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, time INTEGER NOT NULL, counter INTEGER NOT NULL, PRIMARY KEY (scope, author, sequence))",
        "CREATE TABLE carriers_note_acks (scope BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, time INTEGER NOT NULL, PRIMARY KEY (scope, author))",
    ])

    package var owner: String { Self.schema.owner }

    static let day: UInt64 = 86_400_000
    static let noteLife = 7 * day
    static let keyLife = 30 * day
    static let keyRenewal = 7 * day

    private let me: PersonID
    let store: Store

    package init(me: PersonID, store: Store) {
        self.me = me
        self.store = store
    }

    package func apply(_ message: LoggedMessage, _ db: Database) throws {
        guard case .pair = message.scope else { return }
        let row: StatementArguments = [message.scope.key, message.dot.device.bytes, Int64(clamping: message.dot.sequence), Int64(clamping: message.time.milliseconds)]
        switch message.payload.kind {
        case NoteKey.kind.name where message.payload.bytes.count == 32:
            try db.execute(sql: "INSERT OR IGNORE INTO carriers_note_keys (scope, author, sequence, time, secret) VALUES (?, ?, ?, ?, ?)", arguments: row + [message.payload.bytes])
        case ChatKinds.message.name where message.author == me:
            try db.execute(sql: "INSERT OR IGNORE INTO carriers_notes (scope, author, sequence, time, counter) VALUES (?, ?, ?, ?, ?)", arguments: row + [Int64(message.time.counter)])
        default:
            return
        }
    }

    package func holdingsChanged(in scope: LogScope) async {}

    private static func note(_ row: Row, in scope: LogScope, _ db: Database) throws -> Note? {
        guard let author = try? DeviceID(bytes: row["author"]) else { return nil }
        let dot = Dot(device: author, sequence: UInt64(row["sequence"] as Int64))
        let payload: AppPayload?
        switch try ChatProjection.carried(in: scope, dot, db) {
        case .message(let message): payload = message
        case .retracted: payload = nil
        case nil: return nil
        }
        let note = Note(dot: dot, time: UInt64(row["time"] as Int64), counter: UInt32(clamping: row["counter"] as Int64), payload: payload)
        return NoteSheet(notes: [note], acks: []).bytes == nil ? nil : note
    }

    func keys(of author: DeviceID, in scope: LogScope, now: UInt64) -> [NoteKey] {
        (try? store.database.write { db in
            try db.execute(sql: "DELETE FROM carriers_note_keys WHERE time < ?", arguments: [Self.before(Self.keyLife, now)])
            return try Row.fetchAll(db, sql: "SELECT sequence, time, secret FROM carriers_note_keys WHERE scope = ? AND author = ? ORDER BY sequence DESC LIMIT 2", arguments: [scope.key, author.bytes]).map { row in
                NoteKey(sequence: UInt64(row["sequence"] as Int64), time: UInt64(row["time"] as Int64), secret: row["secret"])
            }
        }) ?? []
    }

    func sheet(in scope: LogScope, above floor: [DeviceID: UInt64], holding: [DeviceID: UInt64], now: UInt64) -> NoteSheet {
        (try? store.database.write { db in
            try db.execute(sql: "DELETE FROM carriers_notes WHERE time < ?", arguments: [Self.before(Self.keyLife, now)])
            try db.execute(sql: "DELETE FROM carriers_note_acks WHERE time < ?", arguments: [Self.before(Self.noteLife, now)])
            for (author, through) in floor {
                try db.execute(sql: "DELETE FROM carriers_notes WHERE scope = ? AND author = ? AND sequence <= ?", arguments: [scope.key, author.bytes, Int64(clamping: through)])
            }
            for (author, through) in holding {
                try db.execute(sql: "DELETE FROM carriers_note_acks WHERE scope = ? AND author = ? AND sequence <= ?", arguments: [scope.key, author.bytes, Int64(clamping: through)])
            }
            var sheet = NoteSheet(notes: [], acks: try Row.fetchAll(db, sql: "SELECT author, sequence FROM carriers_note_acks WHERE scope = ? ORDER BY author", arguments: [scope.key]).compactMap { row in
                (try? DeviceID(bytes: row["author"])).map { Dot(device: $0, sequence: UInt64(row["sequence"] as Int64)) }
            })
            for row in try Row.fetchAll(db, sql: "SELECT author, sequence, time, counter FROM carriers_notes WHERE scope = ? AND time >= ? ORDER BY time, author, sequence", arguments: [scope.key, Self.before(Self.noteLife, now)]) {
                guard let note = try Self.note(row, in: scope, db) else { continue }
                var next = sheet
                next.notes.append(note)
                guard next.bytes != nil else { break }
                sheet = next
            }
            return sheet
        }) ?? NoteSheet(notes: [], acks: [])
    }

    func through(_ author: DeviceID, in scope: LogScope, above floor: UInt64, acked: UInt64, now: UInt64) -> UInt64 {
        (try? store.database.read { db in
            var through = floor
            for row in try Row.fetchAll(db, sql: "SELECT author, sequence, time, counter FROM carriers_notes WHERE scope = ? AND author = ? AND sequence > ? AND sequence <= ? ORDER BY sequence", arguments: [scope.key, author.bytes, Int64(clamping: floor), Int64(clamping: acked)]) {
                guard row["time"] as Int64 >= Self.before(Self.noteLife, now), try Self.note(row, in: scope, db) != nil else { break }
                through = UInt64(row["sequence"] as Int64)
            }
            return through
        }) ?? floor
    }

    private static func before(_ life: UInt64, _ now: UInt64) -> Int64 {
        Int64(clamping: now > life ? now - life : 0)
    }

    func acknowledge(_ dots: [Dot], in scope: LogScope, at now: UInt64) {
        try? store.database.write { db in
            for dot in dots {
                try db.execute(sql: "INSERT INTO carriers_note_acks (scope, author, sequence, time) VALUES (?, ?, ?, ?) ON CONFLICT DO UPDATE SET sequence = max(sequence, excluded.sequence), time = excluded.time", arguments: [scope.key, dot.device.bytes, Int64(clamping: dot.sequence), Int64(clamping: now)])
            }
        }
    }
}
