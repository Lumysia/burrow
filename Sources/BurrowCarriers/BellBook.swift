import BurrowChats
import BurrowCore
import BurrowSync
import Foundation
import GRDB

struct BellSecret: Hashable, Sendable, Codable {
    static let kind = KindDescriptor(name: "burrow.bell-key", category: .message(version: 1), maximumBytes: BellKey.byteCount, retention: .forever)

    let bytes: Data
    let since: UInt64
}

package final class BellBook: LogProjection {
    package static let schema = Schema(owner: "carriers bell keys", statements: [
        "CREATE TABLE carriers_bell_keys (scope BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, key BLOB NOT NULL, PRIMARY KEY (scope, author)) WITHOUT ROWID",
    ], derived: true)

    package static let rungSchema = Schema(owner: "carriers rung", statements: [
        "CREATE TABLE carriers_rung (device BLOB NOT NULL, scope BLOB NOT NULL, sequence INTEGER NOT NULL, time INTEGER NOT NULL, PRIMARY KEY (device, scope, sequence)) WITHOUT ROWID",
    ])

    package static let schemas = [schema, rungSchema]

    package var owner: String { Self.schema.owner }

    private let store: Store

    package init(store: Store) {
        self.store = store
    }

    package func apply(_ message: LoggedMessage, _ db: Database) throws {
        guard case .pair = message.scope, message.payload.kind == BellSecret.kind.name, let key = BellKey(message.payload.bytes) else { return }
        try db.execute(
            sql: "INSERT INTO carriers_bell_keys (scope, author, sequence, key) VALUES (?, ?, ?, ?) ON CONFLICT DO UPDATE SET sequence = excluded.sequence, key = excluded.key WHERE excluded.sequence > sequence",
            arguments: [message.scope.key, message.dot.device.bytes, Int64(clamping: message.dot.sequence), key.bytes]
        )
    }

    package func holdingsChanged(in scope: LogScope) async {}

    func key(of author: DeviceID, in scope: LogScope) -> BellKey? {
        (try? store.read { db in
            try Data.fetchOne(db, sql: "SELECT key FROM carriers_bell_keys WHERE scope = ? AND author = ?", arguments: [scope.key, author.bytes])
        }).flatMap { $0.flatMap(BellKey.init) }
    }

    func unrung(for device: DeviceID, from author: DeviceID, in scope: LogScope, after held: UInt64, since: UInt64) -> [SentMessage] {
        (try? store.read { db in
            let rung = try Self.rung(for: device, in: scope, db)
            return try ChatProjection.sent(by: author, in: scope, after: held, since: since, db).filter { !rung.contains(Int64(clamping: $0.dot.sequence)) }
        }) ?? []
    }

    func hasRung(_ device: DeviceID, with bell: DueBell) -> Bool {
        (try? store.read { db in try Self.rung(for: device, in: bell.scope, db) })?.contains(Int64(clamping: bell.letter.sequence)) ?? false
    }

    private static func rung(for device: DeviceID, in scope: LogScope, _ db: Database) throws -> Set<Int64> {
        Set(try Int64.fetchAll(db, sql: "SELECT sequence FROM carriers_rung WHERE device = ? AND scope = ?", arguments: [device.bytes, scope.key]))
    }

    func isUnread(_ dot: Dot, in scope: LogScope) -> Bool {
        (try? store.read { db in try ChatProjection.isUnread(dot, in: scope, db) }) ?? false
    }

    func newest(of author: DeviceID, in scope: LogScope) -> UInt64 {
        (try? store.read { db in try ChatProjection.newest(by: author, in: scope, db) }) ?? 0
    }

    func rang(_ device: DeviceID, with bells: [DueBell], forgettingBefore time: UInt64) {
        try? store.write { db in
            try db.execute(sql: "DELETE FROM carriers_rung WHERE time < ?", arguments: [Int64(clamping: time)])
            for bell in bells {
                try db.execute(sql: "INSERT OR IGNORE INTO carriers_rung (device, scope, sequence, time) VALUES (?, ?, ?, ?)", arguments: [
                    device.bytes, bell.scope.key, Int64(clamping: bell.letter.sequence), Int64(clamping: bell.letter.time),
                ])
            }
        }
    }
}
