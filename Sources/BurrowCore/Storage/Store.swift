import Crypto
import Foundation
import GRDB
import Synchronization

package struct Schema: Sendable {
    package let owner: String
    package let statements: [String]
    package let derived: Bool

    package init(owner: String, statements: [String], derived: Bool = false) {
        self.owner = owner
        self.statements = statements
        self.derived = derived
    }

    var fingerprint: String {
        Data(SHA256.hash(data: Data(([owner, derived ? "derived" : "kept"] + statements).joined(separator: "\n").utf8))).base64EncodedString()
    }
}

public enum StoreError: Error, Hashable, Sendable {
    case differentSchema
    case unreadable(String)
    case unwritable(String)
}

extension StoreError {
    private static let refusals: [ResultCode] = [
        .SQLITE_FULL, .SQLITE_IOERR, .SQLITE_READONLY, .SQLITE_CANTOPEN, .SQLITE_NOMEM, .SQLITE_BUSY, .SQLITE_LOCKED, .SQLITE_INTERRUPT, .SQLITE_ABORT,
    ]

    package init(_ error: any Error) {
        if let error = error as? StoreError {
            self = error
        } else if let error = error as? DatabaseError, Self.refusals.contains(error.resultCode.primaryResultCode) {
            self = .unwritable(String(describing: error))
        } else {
            self = .unreadable(String(describing: error))
        }
    }
}

package final class Store: Sendable {
    static let fileName = "burrow.sqlite"
    private static let overwritesDeletedVersion = 1
    static let retiredOwners: Set = ["carriers rung"]

    private let database: any DatabaseWriter
    private let accesses = DispatchGroup()
    private let isClosed = Mutex(false)

    package convenience init(folder: URL, schemas: [Schema]) throws(StoreError) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try Self.excludeFromBackup(folder)
            try self.init(database: DatabasePool(path: folder.appending(path: Self.fileName).path, configuration: Self.configuration), schemas: schemas)
        } catch let error as StoreError {
            throw error
        } catch {
            throw .unreadable(String(describing: error))
        }
    }

    package static func inMemory(schemas: [Schema]) throws(StoreError) -> Store {
        do {
            return try Store(database: DatabaseQueue(configuration: configuration), schemas: schemas)
        } catch let error as StoreError {
            throw error
        } catch {
            throw .unreadable(String(describing: error))
        }
    }

    private init(database: any DatabaseWriter, schemas: [Schema]) throws {
        self.database = database
        Self.overwriteEarlierDeletions(database)
        try database.write { db in try Self.open(schemas, db) }
        try? Self.emptyLog(database)
    }

    package func read<T>(_ body: (Database) throws -> T) throws -> T {
        try access { try database.read(body) }
    }

    package func write<T>(_ body: (Database) throws -> T) throws -> T {
        try access { try database.write(body) }
    }

    package func erase(_ body: (Database) throws -> Void) throws {
        try access {
            try database.write(body)
            try Self.emptyLog(database)
        }
    }

    package func close() {
        isClosed.withLock { $0 = true }
        accesses.wait()
        try? Self.emptyLog(database)
        try? database.close()
    }

    private func access<T>(_ body: () throws -> T) throws -> T {
        try isClosed.withLock { isClosed in
            guard !isClosed else { throw StoreError.unwritable("closed") }
            accesses.enter()
        }
        defer { accesses.leave() }
        return try body()
    }

    private static var configuration: Configuration {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA secure_delete = ON") }
        return configuration
    }

    private static func emptyLog(_ database: any DatabaseWriter) throws {
        _ = try database.barrierWriteWithoutTransaction { db in try db.checkpoint(.truncate) }
    }

    private static func overwriteEarlierDeletions(_ database: any DatabaseWriter) {
        try? database.barrierWriteWithoutTransaction { db in
            guard try Int.fetchOne(db, sql: "PRAGMA user_version") != overwritesDeletedVersion else { return }
            try db.execute(sql: "VACUUM")
            try db.execute(sql: "PRAGMA user_version = \(overwritesDeletedVersion)")
        }
    }

    private static func open(_ schemas: [Schema], _ db: Database) throws {
        if try db.tableExists("burrow_schema") {
            guard try db.columns(in: "burrow_schema").contains(where: { $0.name == "owner" }) else { throw StoreError.differentSchema }
        } else {
            guard try objects(db).isEmpty else { throw StoreError.differentSchema }
            try db.execute(sql: "CREATE TABLE burrow_schema (owner TEXT PRIMARY KEY NOT NULL, fingerprint TEXT NOT NULL, derived INTEGER NOT NULL, pending INTEGER NOT NULL, objects BLOB NOT NULL) WITHOUT ROWID")
        }
        var stored: [String: (fingerprint: String, derived: Bool, pending: Bool, objects: [String])] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT owner, fingerprint, derived, pending, objects FROM burrow_schema") {
            stored[row["owner"]] = (row["fingerprint"], row["derived"], row["pending"], try JSONDecoder().decode([String].self, from: row["objects"] as Data))
        }
        let owners = Set(schemas.map(\.owner))
        let gone = stored.filter { !owners.contains($0.key) }
        guard gone.allSatisfy({ $0.value.derived || retiredOwners.contains($0.key) }) else { throw StoreError.differentSchema }
        for schema in schemas {
            guard let old = stored[schema.owner] else { continue }
            guard old.fingerprint == schema.fingerprint || old.derived && schema.derived else { throw StoreError.differentSchema }
        }
        for (owner, old) in gone {
            try drop(owner, old.objects, db)
        }
        for schema in schemas where stored[schema.owner].map({ $0.fingerprint != schema.fingerprint || $0.pending }) ?? true {
            if let old = stored[schema.owner] { try drop(schema.owner, old.objects, db) }
            let before = try objects(db)
            for statement in schema.statements { try db.execute(sql: statement) }
            let created = try objects(db).subtracting(before).sorted()
            try db.execute(sql: "INSERT INTO burrow_schema (owner, fingerprint, derived, pending, objects) VALUES (?, ?, ?, ?, ?)", arguments: [
                schema.owner, schema.fingerprint, schema.derived, schema.derived, try JSONEncoder().encode(created),
            ])
        }
    }

    private static func objects(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type IN ('table', 'index') AND name NOT LIKE 'sqlite_%' AND name != 'burrow_schema'"))
    }

    private static func drop(_ owner: String, _ objects: [String], _ db: Database) throws {
        for name in objects {
            let type = try String.fetchOne(db, sql: "SELECT type FROM sqlite_master WHERE name = ?", arguments: [name])
            if type == "table" { try db.execute(sql: "DROP TABLE \(name.quotedDatabaseIdentifier)") }
            if type == "index" { try db.execute(sql: "DROP INDEX \(name.quotedDatabaseIdentifier)") }
        }
        try db.execute(sql: "DELETE FROM burrow_schema WHERE owner = ?", arguments: [owner])
    }

    private static func excludeFromBackup(_ folder: URL) throws {
        #if canImport(Darwin)
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #endif
    }
}

extension Database {
    package func pendingRebuilds() throws -> Set<String> {
        Set(try String.fetchAll(self, sql: "SELECT owner FROM burrow_schema WHERE pending = 1"))
    }

    package func settleRebuilds(_ owners: Set<String>) throws {
        for owner in owners { try execute(sql: "UPDATE burrow_schema SET pending = 0 WHERE owner = ?", arguments: [owner]) }
    }
}
