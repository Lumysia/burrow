import BurrowCore
import Foundation
import GRDB

package enum UnsavedPhrase {
    package static let schema = Schema(owner: "people phrase", statements: ["CREATE TABLE people_unsaved_phrase (person BLOB PRIMARY KEY) WITHOUT ROWID"])

    package static func expect(of person: PersonID, _ db: Database) throws {
        try clear(db)
        try db.execute(sql: "INSERT INTO people_unsaved_phrase (person) VALUES (?)", arguments: [person.bytes])
    }

    static func clear(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM people_unsaved_phrase")
    }

    static func isExpected(of person: PersonID, _ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM people_unsaved_phrase WHERE person = ?)", arguments: [person.bytes]) ?? false
    }
}

extension People {
    package func phrase() throws(BurrowError) -> RecoveryPhrase {
        guard isKeeper, let root else { throw .notAllowed }
        return root.phrase
    }

    package func unsavedPhrase() throws(BurrowError) -> RecoveryPhrase? {
        guard let root, try book.store.reading({ db in try UnsavedPhrase.isExpected(of: root.person, db) }) else { return nil }
        return root.phrase
    }

    package func confirmPhraseSaved() throws(BurrowError) {
        try book.store.writing { db in try UnsavedPhrase.clear(db) }
    }
}
