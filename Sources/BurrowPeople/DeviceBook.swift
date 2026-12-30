import BurrowCore
import Foundation
import GRDB

package enum Learned: Hashable, Sendable {
    case rejected
    case unchanged
    case updated(DeviceListing)
    case recorded(PersonID)
    case conflicting(PersonID)
}

package struct KnownDevice: Hashable, Sendable {
    package let device: ListedDevice
    package let isListed: Bool
}

package final class DeviceBook: Sendable {
    package static let schema = Schema(owner: "people", statements: [
        "CREATE TABLE people_lists (person BLOB PRIMARY KEY, list BLOB NOT NULL, rival BLOB)",
        "CREATE TABLE people_seen (person BLOB NOT NULL, chain INTEGER NOT NULL, version INTEGER NOT NULL, digest BLOB NOT NULL, previous BLOB, list BLOB NOT NULL, PRIMARY KEY (person, chain, version))",
        "CREATE TABLE people_devices (person BLOB NOT NULL, device BLOB NOT NULL, key BLOB NOT NULL, PRIMARY KEY (person, device))",
        "CREATE INDEX people_devices_device ON people_devices (device)",
        "CREATE TABLE people_moves (old BLOB PRIMARY KEY, new BLOB NOT NULL, confirmed INTEGER NOT NULL DEFAULT 0, rival BLOB, change BLOB NOT NULL)",
    ])

    static let strangers = 256
    static let listsPerPerson = 256
    static let devicesPerPerson = 1024

    let store: Store

    package init(store: Store) {
        self.store = store
    }

    package func learn(_ signed: SignedDeviceList) throws(BurrowError) -> Learned {
        guard let listing = signed.verified() else { return .rejected }
        let digest = signed.digest
        return try store.writing { db in
            let person = listing.person.bytes
            guard let row = try Row.fetchOne(db, sql: "SELECT list, rival FROM people_lists WHERE person = ?", arguments: [person]) else {
                try Self.keep(listing, signed, digest, db)
                return .updated(listing)
            }
            guard let current = Self.listing(row["list"]) else { throw BurrowError.store(.unreadable("device list")) }
            guard try Self.hasRoom(for: listing, db) else { return .rejected }
            let verdict = try listing.judged(digest: digest, against: current) { place in try Self.seen(listing.person, place, db) }
            if verdict != .conflict { try Self.see(listing, signed, digest, db) }
            switch verdict {
            case .known:
                return .unchanged
            case .older:
                return try Self.record(listing, db) ? .recorded(listing.person) : .unchanged
            case .conflict:
                if (row["rival"] as Data?) == nil {
                    try db.execute(sql: "UPDATE people_lists SET rival = ? WHERE person = ?", arguments: [try Wire.encode(signed), person])
                }
                return .conflicting(listing.person)
            case .newer:
                guard (row["rival"] as Data?) == nil else { return .conflicting(listing.person) }
                try Self.keep(listing, signed, digest, db)
                return .updated(listing)
            }
        }
    }

    package static func vouches(_ listing: DeviceListing, _ digest: Digest, for device: DeviceID, _ db: Database) throws -> Bool {
        guard listing.device(device) != nil else { return false }
        guard let row = try Row.fetchOne(db, sql: "SELECT list, rival FROM people_lists WHERE person = ?", arguments: [listing.person.bytes]) else { return true }
        guard let current = Self.listing(row["list"]) else { throw BurrowError.store(.unreadable("device list")) }
        if current.device(device) != nil { return true }
        guard (row["rival"] as Data?) == nil else { return false }
        return try listing.judged(digest: digest, against: current) { place in try seen(listing.person, place, db) } == .newer
    }

    package func current(of person: PersonID) throws(BurrowError) -> SignedDeviceList? {
        try store.reading { db in
            try Data.fetchOne(db, sql: "SELECT list FROM people_lists WHERE person = ?", arguments: [person.bytes]).flatMap(SignedDeviceList.decode)
        }
    }

    package func listing(of person: PersonID) throws(BurrowError) -> DeviceListing? {
        try current(of: person)?.listing
    }

    package func isConflicting(_ person: PersonID) throws(BurrowError) -> Bool {
        try store.reading { db in
            try Row.fetchOne(db, sql: "SELECT rival IS NOT NULL AS conflicting FROM people_lists WHERE person = ?", arguments: [person.bytes])?["conflicting"] ?? false
        }
    }

    package func rival(of person: PersonID) throws(BurrowError) -> SignedDeviceList? {
        try store.reading { db in
            try Data.fetchOne(db, sql: "SELECT rival FROM people_lists WHERE person = ?", arguments: [person.bytes]).flatMap(SignedDeviceList.decode)
        }
    }

    package func devices(of person: PersonID) throws(BurrowError) -> [KnownDevice] {
        let listed = Set(try listing(of: person)?.devices.map(\.id) ?? [])
        return try store.reading { db in
            try Row.fetchAll(db, sql: "SELECT device, key FROM people_devices WHERE person = ? ORDER BY device", arguments: [person.bytes]).compactMap { row in
                guard let key = try? Wire.decode(VerifyingKey.self, from: row["key"], limit: 4096) else { return nil }
                let device = ListedDevice(of: person, verifyingKey: key)
                return KnownDevice(device: device, isListed: listed.contains(device.id))
            }
        }
    }

    package func listing(of person: PersonID, withID digest: Digest) throws(BurrowError) -> DeviceListing? {
        try store.reading { db in
            try Data.fetchOne(db, sql: "SELECT list FROM people_seen WHERE person = ? AND digest = ?", arguments: [person.bytes, try Wire.encode(digest)])
        }.flatMap(Self.listing)
    }

    package func settle(_ person: PersonID, keeping chosen: Digest) throws(BurrowError) {
        try store.writing { db in
            guard let rivalBytes = try Data.fetchOne(db, sql: "SELECT rival FROM people_lists WHERE person = ?", arguments: [person.bytes]),
                  let rival = SignedDeviceList.decode(rivalBytes)
            else { return }
            if rival.digest == chosen, let listing = rival.verified() {
                try db.execute(sql: "UPDATE people_lists SET list = ?, rival = NULL WHERE person = ?", arguments: [rivalBytes, person.bytes])
                try Self.record(listing, db)
            } else {
                try db.execute(sql: "UPDATE people_lists SET rival = NULL WHERE person = ?", arguments: [person.bytes])
            }
        }
    }

    package func move(_ old: PersonID, to new: PersonID, by change: SignedRootChange) throws(BurrowError) -> Bool {
        let bytes = try Wire.encode(change)
        return try store.writing { db in try Self.move(old, to: new, by: bytes, db) }
    }

    static func move(_ old: PersonID, to new: PersonID, by change: Data, _ db: Database) throws -> Bool {
        if let known = try Data.fetchOne(db, sql: "SELECT new FROM people_moves WHERE old = ?", arguments: [old.bytes]) {
            guard known != new.bytes else { return true }
            try db.execute(sql: "UPDATE people_moves SET rival = ? WHERE old = ?", arguments: [new.bytes, old.bytes])
            return false
        }
        try db.execute(sql: "INSERT INTO people_moves (old, new, change) VALUES (?, ?, ?)", arguments: [old.bytes, new.bytes, change])
        return true
    }

    package func moved(_ old: PersonID) throws(BurrowError) -> (new: PersonID, confirmed: Bool, contested: Bool)? {
        try store.reading { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT new, confirmed, rival FROM people_moves WHERE old = ?", arguments: [old.bytes]),
                  let new = try? PersonID(bytes: row["new"])
            else { return nil }
            return (new, (row["confirmed"] as Int64) != 0, (row["rival"] as Data?) != nil)
        }
    }

    package func change(to new: PersonID) throws(BurrowError) -> SignedRootChange? {
        try store.reading { db in
            try Data.fetchOne(db, sql: "SELECT change FROM people_moves WHERE new = ? AND rival IS NULL", arguments: [new.bytes]).flatMap { try? Wire.decode(SignedRootChange.self, from: $0, limit: PeopleKinds.rootChange.maximumBytes) }
        }
    }

    package func mover(to new: PersonID) throws(BurrowError) -> PersonID? {
        try store.reading { db in
            try Data.fetchOne(db, sql: "SELECT old FROM people_moves WHERE new = ? AND rival IS NULL", arguments: [new.bytes]).flatMap { try? PersonID(bytes: $0) }
        }
    }

    package func confirmedMove(to new: PersonID) throws(BurrowError) -> PersonID? {
        try store.reading { db in
            try Data.fetchOne(db, sql: "SELECT old FROM people_moves WHERE new = ? AND confirmed = 1 AND rival IS NULL", arguments: [new.bytes]).flatMap { try? PersonID(bytes: $0) }
        }
    }

    package func confirmMove(_ old: PersonID) throws(BurrowError) {
        try store.writing { db in try Self.confirmMove(old, db) }
    }

    static func confirmMove(_ old: PersonID, _ db: Database) throws {
        try db.execute(sql: "UPDATE people_moves SET confirmed = 1 WHERE old = ? AND rival IS NULL", arguments: [old.bytes])
    }

    package func published() throws(BurrowError) -> Digest? {
        try store.reading { db in try Data.fetchOne(db, sql: "SELECT published FROM people_self") }.flatMap { try? Wire.decode(Digest.self, from: $0, limit: 1024) }
    }

    package func setPublished(_ digest: Digest) throws(BurrowError) {
        try store.writing { db in try db.execute(sql: "UPDATE people_self SET published = ?", arguments: [try Wire.encode(digest)]) }
    }

    package func owner(of device: DeviceID) throws(BurrowError) -> PersonID? {
        try store.reading { db in
            try Data.fetchOne(db, sql: "SELECT person FROM people_devices WHERE device = ?", arguments: [device.bytes]).flatMap { try? PersonID(bytes: $0) }
        }
    }

    package func isKnown(_ person: PersonID) throws(BurrowError) -> Bool {
        try store.reading { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM people_lists WHERE person = ?)", arguments: [person.bytes]) ?? false }
    }

    func forgetStrangers(except people: Set<PersonID>, authors: Set<DeviceID>) throws(BurrowError) {
        try store.writing { db in
            var needed = Set(people.map(\.bytes))
            for move in try Row.fetchAll(db, sql: "SELECT old, new, confirmed FROM people_moves") {
                let (old, new): (Data, Data) = (move["old"], move["new"])
                if people.contains(where: { $0.bytes == old || ($0.bytes == new && move["confirmed"] == true) }) { needed.formUnion([old, new]) }
            }
            let writers = Set(authors.map(\.bytes))
            let strangers = try Data.fetchAll(db, sql: "SELECT person FROM people_lists ORDER BY rowid DESC").filter { !needed.contains($0) }
            for person in strangers.dropFirst(Self.strangers) {
                let devices = try Data.fetchAll(db, sql: "SELECT device FROM people_devices WHERE person = ?", arguments: [person])
                guard writers.isDisjoint(with: devices) else { continue }
                for table in ["people_lists", "people_seen", "people_devices"] {
                    try db.execute(sql: "DELETE FROM \(table) WHERE person = ?", arguments: [person])
                }
                try db.execute(sql: "DELETE FROM people_moves WHERE old = ?", arguments: [person])
            }
        }
    }

    private static func hasRoom(for listing: DeviceListing, _ db: Database) throws -> Bool {
        let known = Set(try Data.fetchAll(db, sql: "SELECT device FROM people_devices WHERE person = ?", arguments: [listing.person.bytes]))
        return known.union(listing.devices.map(\.id.bytes)).count <= devicesPerPerson
    }

    private static func keep(_ listing: DeviceListing, _ signed: SignedDeviceList, _ digest: Digest, _ db: Database) throws {
        try db.execute(sql: "INSERT INTO people_lists (person, list) VALUES (?, ?) ON CONFLICT (person) DO UPDATE SET list = excluded.list", arguments: [listing.person.bytes, try Wire.encode(signed)])
        try see(listing, signed, digest, db)
        try record(listing, db)
    }

    private static func see(_ listing: DeviceListing, _ signed: SignedDeviceList, _ digest: Digest, _ db: Database) throws {
        try db.execute(
            sql: "INSERT OR IGNORE INTO people_seen (person, chain, version, digest, previous, list) VALUES (?, ?, ?, ?, ?, ?)",
            arguments: [listing.person.bytes, Int64(listing.chain), Int64(listing.version), try Wire.encode(digest), try listing.previous.map(Wire.encode), try Wire.encode(signed)]
        )
        try db.execute(
            sql: "DELETE FROM people_seen WHERE person = ? AND rowid NOT IN (SELECT rowid FROM people_seen WHERE person = ? ORDER BY chain DESC, version DESC LIMIT ?)",
            arguments: [listing.person.bytes, listing.person.bytes, listsPerPerson]
        )
    }

    @discardableResult
    private static func record(_ listing: DeviceListing, _ db: Database) throws -> Bool {
        var added = false
        for device in listing.devices {
            try db.execute(
                sql: "INSERT OR IGNORE INTO people_devices (person, device, key) VALUES (?, ?, ?)",
                arguments: [listing.person.bytes, device.id.bytes, try Wire.encode(device.verifyingKey)]
            )
            added = added || db.changesCount > 0
        }
        return added
    }

    private static func seen(_ person: PersonID, _ place: ListPlace, _ db: Database) throws -> SeenList? {
        guard let row = try Row.fetchOne(db, sql: "SELECT digest, previous FROM people_seen WHERE person = ? AND chain = ? AND version = ?", arguments: [person.bytes, Int64(place.chain), Int64(place.version)]),
              let digest = try? Wire.decode(Digest.self, from: row["digest"], limit: 1024)
        else { return nil }
        let previous = (row["previous"] as Data?).flatMap { try? Wire.decode(Digest.self, from: $0, limit: 1024) }
        return SeenList(digest: digest, previous: previous)
    }

    private static func listing(_ bytes: Data) -> DeviceListing? {
        SignedDeviceList.decode(bytes)?.listing
    }
}
