import BurrowCore
import Foundation
import GRDB

package enum SyncTables {
    package static let schema = Schema(owner: "sync", statements: [
        "CREATE TABLE sync_kinds (name TEXT PRIMARY KEY NOT NULL, identity TEXT NOT NULL) WITHOUT ROWID",
        "CREATE TABLE sync_scopes (scope BLOB PRIMARY KEY NOT NULL, joined INTEGER NOT NULL) WITHOUT ROWID",
        "CREATE TABLE sync_entries (scope BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, digest BLOB NOT NULL, signed BLOB NOT NULL, applied INTEGER NOT NULL, PRIMARY KEY (scope, author, sequence)) WITHOUT ROWID",
        "CREATE TABLE sync_logs (scope BLOB NOT NULL, author BLOB NOT NULL, contiguous INTEGER NOT NULL, head BLOB, forked INTEGER NOT NULL, PRIMARY KEY (scope, author)) WITHOUT ROWID",
        "CREATE TABLE sync_pruned (scope BLOB NOT NULL, author BLOB NOT NULL, first INTEGER NOT NULL, last INTEGER NOT NULL, unseen INTEGER NOT NULL, PRIMARY KEY (scope, author, first)) WITHOUT ROWID",
        "CREATE TABLE sync_reports (scope BLOB NOT NULL, author BLOB NOT NULL, reporter BLOB NOT NULL, contiguous INTEGER NOT NULL, highest INTEGER NOT NULL, PRIMARY KEY (scope, author, reporter)) WITHOUT ROWID",
        "CREATE TABLE sync_values (kind TEXT NOT NULL, rule TEXT NOT NULL, scope BLOB NOT NULL, person BLOB NOT NULL, item BLOB NOT NULL, device BLOB NOT NULL, sequence INTEGER NOT NULL, time BLOB, value BLOB, number BLOB, PRIMARY KEY (kind, rule, scope, person, item, device, sequence)) WITHOUT ROWID",
        "CREATE INDEX sync_values_dot ON sync_values (kind, rule, scope, device, sequence)",
        "CREATE TABLE sync_sender_keys (id BLOB PRIMARY KEY NOT NULL, scope BLOB NOT NULL, author BLOB NOT NULL, seed BLOB NOT NULL, readers BLOB NOT NULL, created INTEGER NOT NULL) WITHOUT ROWID",
        "CREATE INDEX sync_sender_keys_current ON sync_sender_keys (scope, author, created)",
        "CREATE TABLE sync_superseded (kind TEXT NOT NULL, rule TEXT NOT NULL, scope BLOB NOT NULL, device BLOB NOT NULL, sequence INTEGER NOT NULL, PRIMARY KEY (kind, rule, scope, device, sequence)) WITHOUT ROWID",
    ])
}

struct LogPosition: Hashable, Sendable {
    let contiguous: UInt64
    let head: Digest?
    let forked: Bool
}

package struct LogKey: Hashable, Sendable, Codable {
    package let scope: LogScope
    package let author: DeviceID

    package init(scope: LogScope, author: DeviceID) {
        self.scope = scope
        self.author = author
    }
}

package struct Holding: Hashable, Sendable, Codable {
    let author: DeviceID
    let contiguous: UInt64
    let highest: UInt64
}

extension Database {
    func log(_ scope: LogScope, _ author: DeviceID) throws -> LogPosition {
        let row = try Row.fetchOne(self, sql: "SELECT contiguous, head, forked FROM sync_logs WHERE scope = ? AND author = ?", arguments: [scope.key, author.bytes])
        return row.map { LogPosition(contiguous: UInt64($0["contiguous"] as Int64), head: ($0["head"] as Data?).flatMap { try? Wire.decode(Digest.self, from: $0, limit: 256) }, forked: $0["forked"]) } ?? LogPosition(contiguous: 0, head: nil, forked: false)
    }

    func setPosition(_ contiguous: UInt64, head: Digest?, _ scope: LogScope, _ author: DeviceID) throws {
        try execute(sql: """
            INSERT INTO sync_logs (scope, author, contiguous, head, forked) VALUES (?, ?, ?, ?, 0)
            ON CONFLICT (scope, author) DO UPDATE SET contiguous = excluded.contiguous, head = excluded.head
            """, arguments: [scope.key, author.bytes, Int64(clamping: contiguous), try head.map { try Wire.encode($0) }])
    }

    func markForked(_ scope: LogScope, _ author: DeviceID) throws {
        try execute(sql: """
            INSERT INTO sync_logs (scope, author, contiguous, head, forked) VALUES (?, ?, 0, NULL, 1)
            ON CONFLICT (scope, author) DO UPDATE SET forked = 1
            """, arguments: [scope.key, author.bytes])
    }

    func storedEntry(_ scope: LogScope, _ author: DeviceID, _ sequence: UInt64) throws -> (signed: SignedEntry, applied: Bool)? {
        guard let row = try Row.fetchOne(self, sql: "SELECT signed, digest, applied FROM sync_entries WHERE scope = ? AND author = ? AND sequence = ?", arguments: [scope.key, author.bytes, Int64(clamping: sequence)]),
              let signed = try? Wire.decode(SignedEntry.self, from: row["signed"], limit: SignedEntry.maximumBytes)
        else { return nil }
        return (signed, row["applied"])
    }

    func furthest(of author: DeviceID, in scope: LogScope, among devices: [ScopeDevice]) throws -> UInt64 {
        let contiguous = try log(scope, author).contiguous
        guard let device = devices.first(where: { $0.peer.device == author }) else { return contiguous }
        guard let last = device.lastSequence else { return .max }
        guard let end = device.end, end.sequence > contiguous else { return max(last, contiguous) }
        let isRefuted = try storedEntry(scope, author, end.sequence).map { $0.signed.digest != end.head } ?? false
        return isRefuted ? max(last, contiguous) : end.sequence
    }

    func firstEntry(leadingTo end: LogEnd, above position: LogPosition, in scope: LogScope) throws -> UInt64? {
        let pruned = try pruned(scope, end.device)
        var (sequence, expected) = (end.sequence, end.head as Digest?)
        while sequence > position.contiguous, !pruned.contains(where: { $0.range.contains(sequence) }) {
            guard let signed = try storedEntry(scope, end.device, sequence)?.signed, signed.digest == expected, let body = signed.decoded() else { return nil }
            (sequence, expected) = (sequence - 1, body.previous)
        }
        guard sequence < end.sequence, sequence > position.contiguous || position.head.map({ $0 == expected }) ?? true else { return nil }
        return sequence + 1
    }

    func storeEntry(_ signed: SignedEntry, _ body: EntryBody, applied: Bool) throws {
        try execute(sql: "INSERT OR IGNORE INTO sync_entries (scope, author, sequence, digest, signed, applied) VALUES (?, ?, ?, ?, ?, ?)", arguments: [
            body.scope.key, body.author.bytes, Int64(clamping: body.sequence), signed.digest.bytes, try Wire.encode(signed), applied,
        ])
    }

    func markApplied(_ scope: LogScope, _ author: DeviceID, _ sequence: UInt64) throws {
        try execute(sql: "UPDATE sync_entries SET applied = 1 WHERE scope = ? AND author = ? AND sequence = ?", arguments: [scope.key, author.bytes, Int64(clamping: sequence)])
    }

    func entries(_ scope: LogScope, _ author: DeviceID, after sequence: UInt64, through last: UInt64) throws -> [SignedEntry] {
        try Data.fetchAll(self, sql: "SELECT signed FROM sync_entries WHERE scope = ? AND author = ? AND sequence > ? AND sequence <= ? AND applied = 1 ORDER BY sequence", arguments: [scope.key, author.bytes, Int64(clamping: sequence), Int64(clamping: last)])
            .compactMap { try? Wire.decode(SignedEntry.self, from: $0, limit: SignedEntry.maximumBytes) }
    }

    func page(_ scope: LogScope, _ author: DeviceID, after sequence: UInt64, through last: UInt64, limit: Int) throws -> [(sequence: UInt64, entry: SignedEntry)] {
        try Row.fetchAll(self, sql: "SELECT sequence, signed FROM sync_entries WHERE scope = ? AND author = ? AND sequence > ? AND sequence <= ? AND applied = 1 ORDER BY sequence LIMIT ?", arguments: [scope.key, author.bytes, Int64(clamping: sequence), Int64(clamping: last), limit])
            .compactMap { row in (try? Wire.decode(SignedEntry.self, from: row["signed"], limit: SignedEntry.maximumBytes)).map { (UInt64(row["sequence"] as Int64), $0) } }
    }

    func logs(applied: Bool) throws -> [LogKey] {
        try Row.fetchAll(self, sql: "SELECT DISTINCT scope, author FROM sync_entries WHERE applied = ?", arguments: [applied]).compactMap { row in
            guard let scope = try? Wire.decode(LogScope.self, from: row["scope"] as Data, limit: 1024), let author = try? DeviceID(bytes: row["author"]) else { return nil }
            return LogKey(scope: scope, author: author)
        }
    }

    func highestStored(_ scope: LogScope, _ author: DeviceID) throws -> UInt64 {
        UInt64(try Int64.fetchOne(self, sql: "SELECT MAX(sequence) FROM sync_entries WHERE scope = ? AND author = ?", arguments: [scope.key, author.bytes]) ?? 0)
    }

    func authors(in scope: LogScope) throws -> [DeviceID] {
        try Data.fetchAll(self, sql: "SELECT author FROM sync_logs WHERE scope = ? UNION SELECT author FROM sync_reports WHERE scope = ?", arguments: [scope.key, scope.key])
            .compactMap { try? DeviceID(bytes: $0) }
    }

    func loggedAuthors(in scope: LogScope) throws -> Set<DeviceID> {
        Set(try Data.fetchAll(self, sql: "SELECT author FROM sync_logs WHERE scope = ?", arguments: [scope.key]).compactMap { try? DeviceID(bytes: $0) })
    }

    func forgetReports(in scope: LogScope, except known: Set<DeviceID>) throws {
        for author in Set(try authors(in: scope)).subtracting(known) {
            try execute(sql: "DELETE FROM sync_reports WHERE scope = ? AND author = ?", arguments: [scope.key, author.bytes])
        }
    }

    func holdings(_ scope: LogScope) throws -> [Holding] {
        try authors(in: scope).map { author in
            Holding(author: author, contiguous: try log(scope, author).contiguous, highest: try highestStored(scope, author))
        }
    }

    func pruned(_ scope: LogScope, _ author: DeviceID) throws -> [(range: ClosedRange<UInt64>, unseen: Bool)] {
        try Row.fetchAll(self, sql: "SELECT first, last, unseen FROM sync_pruned WHERE scope = ? AND author = ? ORDER BY first", arguments: [scope.key, author.bytes])
            .map { (UInt64($0["first"] as Int64)...UInt64($0["last"] as Int64), $0["unseen"] as Bool) }
    }

    func recordPruned(_ range: ClosedRange<UInt64>, unseen: Bool, _ scope: LogScope, _ author: DeviceID) throws {
        try execute(sql: "INSERT INTO sync_pruned (scope, author, first, last, unseen) VALUES (?, ?, ?, ?, ?) ON CONFLICT (scope, author, first) DO UPDATE SET last = MAX(last, excluded.last)", arguments: [scope.key, author.bytes, Int64(clamping: range.lowerBound), Int64(clamping: range.upperBound), unseen])
        try execute(sql: "DELETE FROM sync_entries WHERE scope = ? AND author = ? AND sequence >= ? AND sequence <= ?", arguments: [scope.key, author.bytes, Int64(clamping: range.lowerBound), Int64(clamping: range.upperBound)])
    }

    func report(_ holding: Holding, from reporter: DeviceID, in scope: LogScope) throws {
        try execute(sql: """
            INSERT INTO sync_reports (scope, author, reporter, contiguous, highest) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT (scope, author, reporter) DO UPDATE SET contiguous = excluded.contiguous, highest = excluded.highest
            """, arguments: [scope.key, holding.author.bytes, reporter.bytes, Int64(clamping: holding.contiguous), Int64(clamping: holding.highest)])
    }

    func reports(_ scope: LogScope, _ author: DeviceID) throws -> [DeviceID: Holding] {
        var reports: [DeviceID: Holding] = [:]
        for row in try Row.fetchAll(self, sql: "SELECT reporter, contiguous, highest FROM sync_reports WHERE scope = ? AND author = ?", arguments: [scope.key, author.bytes]) {
            guard let reporter = try? DeviceID(bytes: row["reporter"]) else { continue }
            reports[reporter] = Holding(author: author, contiguous: UInt64(row["contiguous"] as Int64), highest: UInt64(row["highest"] as Int64))
        }
        return reports
    }

    func joined(_ scope: LogScope, at now: HybridTime) throws -> UInt64 {
        try execute(sql: "INSERT OR IGNORE INTO sync_scopes (scope, joined) VALUES (?, ?)", arguments: [scope.key, Int64(clamping: now.milliseconds)])
        return UInt64(try Int64.fetchOne(self, sql: "SELECT joined FROM sync_scopes WHERE scope = ?", arguments: [scope.key]) ?? 0)
    }

    func knownScopes() throws -> [LogScope] {
        try Data.fetchAll(self, sql: "SELECT scope FROM sync_scopes UNION SELECT scope FROM sync_logs").compactMap { try? Wire.decode(LogScope.self, from: $0, limit: 1024) }
    }
}
