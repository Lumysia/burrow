import Crypto
import Foundation
import GRDB

package struct Schema: Sendable {
    package let owner: String
    package let statements: [String]

    package init(owner: String, statements: [String]) {
        self.owner = owner
        self.statements = statements
    }
}

public enum StoreError: Error, Hashable, Sendable {
    case differentSchema
    case unreadable(String)
}

package final class Store: Sendable {
    static let fileName = "burrow.sqlite"

    package let database: any DatabaseWriter

    package convenience init(folder: URL, schemas: [Schema]) throws(StoreError) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.excludeFromBackup(folder)
            try self.init(database: DatabasePool(path: folder.appending(path: Self.fileName).path), schemas: schemas)
        } catch let error as StoreError {
            throw error
        } catch {
            throw .unreadable(String(describing: error))
        }
    }

    package static func inMemory(schemas: [Schema]) throws(StoreError) -> Store {
        do {
            return try Store(database: DatabaseQueue(), schemas: schemas)
        } catch let error as StoreError {
            throw error
        } catch {
            throw .unreadable(String(describing: error))
        }
    }

    private init(database: any DatabaseWriter, schemas: [Schema]) throws {
        self.database = database
        let fingerprint = Self.fingerprint(schemas)
        try database.write { db in
            if try db.tableExists("burrow_schema") {
                let stored = try String.fetchOne(db, sql: "SELECT fingerprint FROM burrow_schema")
                guard stored == fingerprint else { throw StoreError.differentSchema }
                return
            }
            try db.execute(sql: "CREATE TABLE burrow_schema (fingerprint TEXT NOT NULL)")
            try db.execute(sql: "INSERT INTO burrow_schema (fingerprint) VALUES (?)", arguments: [fingerprint])
            for statement in schemas.flatMap(\.statements) {
                try db.execute(sql: statement)
            }
        }
    }

    static func fingerprint(_ schemas: [Schema]) -> String {
        let text = schemas.sorted { $0.owner < $1.owner }.map { ([$0.owner] + $0.statements).joined(separator: "\n") }.joined(separator: "\n\n")
        return Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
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
