import BurrowCore
import BurrowSync
import Foundation
import GRDB

package struct KeepingPolicy: Hashable, Sendable {
    static let longestLife: Duration = .seconds(14 * 86_400)

    package let perFriend: Int
    package let life: Duration

    package init(perFriend: Int = 256 << 20, life: Duration = .seconds(7 * 86_400)) {
        self.perFriend = perFriend
        self.life = min(life, Self.longestLife)
    }
}

package struct KeptParcel: Hashable, Sendable {
    package let id: Int64
    package let parcel: SealedParcel
}

package final class KeptParcels: Sendable {
    package static let schema = Schema(owner: "carriers keeping", statements: [
        "CREATE TABLE carriers_kept (id INTEGER PRIMARY KEY, sender BLOB NOT NULL, recipient_key BLOB NOT NULL, expires INTEGER NOT NULL, size INTEGER NOT NULL, parcel BLOB NOT NULL)",
        "CREATE INDEX carriers_kept_key ON carriers_kept (recipient_key)",
    ])

    let store: Store
    private let policy: KeepingPolicy
    private let now: @Sendable () -> UInt64

    package init(store: Store, policy: KeepingPolicy = KeepingPolicy(), now: @escaping @Sendable () -> UInt64) {
        self.store = store
        self.policy = policy
        self.now = now
    }

    func keep(_ parcel: SealedParcel, from sender: PersonID) -> UInt64? {
        guard let bytes = try? Wire.encode(parcel), bytes.count <= policy.perFriend else { return nil }
        let now = now()
        let expires = now + UInt64(policy.life.components.seconds) * 1000
        return try? write { db in
            try Self.forgetExpired(at: now, db)
            try db.execute(sql: "INSERT INTO carriers_kept (sender, recipient_key, expires, size, parcel) VALUES (?, ?, ?, ?, ?)", arguments: [
                sender.bytes, try Wire.encode(parcel.recipientKey), Int64(clamping: expires), bytes.count, bytes,
            ])
            var total = try Int.fetchOne(db, sql: "SELECT SUM(size) FROM carriers_kept WHERE sender = ?", arguments: [sender.bytes]) ?? 0
            while total > policy.perFriend, let oldest = try Row.fetchOne(db, sql: "SELECT id, size FROM carriers_kept WHERE sender = ? ORDER BY id LIMIT 1", arguments: [sender.bytes]) {
                try db.execute(sql: "DELETE FROM carriers_kept WHERE id = ?", arguments: [oldest["id"] as Int64])
                total -= oldest["size"] as Int
            }
            return expires
        }
    }

    func waiting(for keys: [Digest]) -> [KeptParcel] {
        let now = now()
        return (try? write { db in
            try Self.forgetExpired(at: now, db)
            return try keys.flatMap { key in
                try Row.fetchAll(db, sql: "SELECT id, parcel FROM carriers_kept WHERE recipient_key = ? ORDER BY id", arguments: [try Wire.encode(key)]).compactMap { row in
                    (try? Wire.decode(SealedParcel.self, from: row["parcel"], limit: SealedParcel.maximumBytes)).map { KeptParcel(id: row["id"], parcel: $0) }
                }
            }
        }) ?? []
    }

    func taken(_ ids: Set<Int64>) {
        try? write { db in
            for id in ids { try db.execute(sql: "DELETE FROM carriers_kept WHERE id = ?", arguments: [id]) }
        }
    }

    private static func forgetExpired(at now: UInt64, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM carriers_kept WHERE expires <= ?", arguments: [Int64(clamping: now)])
    }

    private func write<T>(_ body: (Database) throws -> T) throws -> T {
        try store.database.write(body)
    }
}
