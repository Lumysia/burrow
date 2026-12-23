import BurrowCore
import Foundation
import GRDB

package final class OpeningKeys: Sendable {
    package static let schema = Schema(owner: "people keys", statements: [
        "CREATE TABLE people_opening (id BLOB PRIMARY KEY, issued INTEGER NOT NULL)",
    ])

    static let day: UInt64 = 86_400_000
    package static let renewal = 7 * day
    package static let sealable = 56 * day
    package static let kept = 70 * day

    let store: Store
    let secrets: any SecretStore

    package init(store: Store, secrets: any SecretStore) {
        self.store = store
        self.secrets = secrets
    }

    package func newest() throws(BurrowError) -> ReceivingKey? {
        let row = try store.reading { db in try Row.fetchOne(db, sql: "SELECT id, issued FROM people_opening ORDER BY issued DESC LIMIT 1") }
        guard let row, let id = try? Wire.decode(Digest.self, from: row["id"], limit: 1024), let key = try key(for: id) else { return nil }
        return ReceivingKey(key: key.sealingKey, issued: UInt64(row["issued"] as Int64))
    }

    package func held() throws(BurrowError) -> [OpeningKey] {
        try store.reading { db in try Data.fetchAll(db, sql: "SELECT id FROM people_opening ORDER BY issued DESC") }
            .compactMap { try? Wire.decode(Digest.self, from: $0, limit: 1024) }.compactMap { try? key(for: $0) }
    }

    package func key(for id: Digest) throws(BurrowError) -> OpeningKey? {
        try secrets.reading(Self.secretName(id)).flatMap { try? OpeningKey(seed: $0, suite: id.suite) }
    }

    package func renew(at now: UInt64) throws(BurrowError) -> ReceivingKey? {
        if let newest = try newest(), newest.issued + Self.renewal > now { return nil }
        let key = OpeningKey.generate()
        let id = key.sealingKey.digest
        try secrets.writing(key.seed, as: Self.secretName(id))
        try store.writing { db in try db.execute(sql: "INSERT INTO people_opening (id, issued) VALUES (?, ?)", arguments: [try Wire.encode(id), Int64(now)]) }
        return ReceivingKey(key: key.sealingKey, issued: now)
    }

    package func forgetOld(at now: UInt64) throws(BurrowError) {
        guard now > Self.kept else { return }
        try forget(issuedBefore: now - Self.kept)
    }

    package func forgetAll() throws(BurrowError) {
        try forget(issuedBefore: UInt64(Int64.max))
    }

    private func forget(issuedBefore time: UInt64) throws(BurrowError) {
        let old = try store.reading { db in
            try Data.fetchAll(db, sql: "SELECT id FROM people_opening WHERE issued < ?", arguments: [Int64(time)])
        }
        for bytes in old {
            guard let id = try? Wire.decode(Digest.self, from: bytes, limit: 1024) else { continue }
            try secrets.deleting(Self.secretName(id))
            try store.writing { db in try db.execute(sql: "DELETE FROM people_opening WHERE id = ?", arguments: [bytes]) }
        }
    }

    static func secretName(_ id: Digest) -> String {
        "opening-\(id.suite.rawValue)-" + id.bytes.map { String(format: "%02x", $0) }.joined()
    }
}

extension ReceivingKey {
    package func isSealable(at now: UInt64) -> Bool {
        issued + OpeningKeys.sealable > now
    }
}
