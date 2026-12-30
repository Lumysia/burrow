import BurrowTestSupport
import Foundation
import GRDB
import Testing
@testable import BurrowCore

struct StorageTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "burrow-tests-\(UUID().uuidString)")
    let schema = Schema(owner: "test", statements: ["CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"])

    @Test func aStoreReopensWithTheSameSchemaAndRefusesAnother() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(folder: folder, schemas: [schema])
        try store.write { try $0.execute(sql: "INSERT INTO notes (body) VALUES ('kept')") }
        let reopened = try Store(folder: folder, schemas: [schema])
        #expect(try reopened.read { try String.fetchOne($0, sql: "SELECT body FROM notes") } == "kept")
        let changed = Schema(owner: "test", statements: schema.statements + ["CREATE INDEX notes_body ON notes (body)"])
        #expect(throws: StoreError.differentSchema) { try Store(folder: folder, schemas: [changed]) }
        #expect(throws: StoreError.differentSchema) { try Store(folder: folder, schemas: []) }
    }

    @Test func aStoreWithATableOfARetiredPartOpensWithoutIt() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let retired = Schema(owner: "carriers rung", statements: ["CREATE TABLE carriers_rung (device BLOB PRIMARY KEY NOT NULL)"])
        try Store(folder: folder, schemas: [schema, retired]).write { try $0.execute(sql: "INSERT INTO notes (body) VALUES ('kept')") }
        for _ in 0..<2 {
            let store = try Store(folder: folder, schemas: [schema])
            #expect(try store.read { try String.fetchOne($0, sql: "SELECT body FROM notes") } == "kept")
            #expect(try store.read { try !$0.tableExists("carriers_rung") })
        }
    }

    @Test func aChangedDerivedSchemaIsRebuiltAndKeptTablesStay() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let derived = Schema(owner: "view", statements: ["CREATE TABLE shown (id INTEGER PRIMARY KEY)", "CREATE VIRTUAL TABLE found USING fts5(text)"], derived: true)
        let store = try Store(folder: folder, schemas: [schema, derived])
        #expect(try store.read { try $0.pendingRebuilds() } == ["view"])
        try store.write { db in
            try db.execute(sql: "INSERT INTO notes (body) VALUES ('kept')")
            try db.execute(sql: "INSERT INTO shown (id) VALUES (1)")
        }
        let unsettled = try Store(folder: folder, schemas: [derived, schema])
        #expect(try unsettled.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM shown") } == 0)
        try unsettled.write { db in
            try db.execute(sql: "INSERT INTO shown (id) VALUES (1)")
            try db.settleRebuilds(["view"])
        }
        let settled = try Store(folder: folder, schemas: [derived, schema])
        #expect(try settled.read { try $0.pendingRebuilds() }.isEmpty)
        #expect(try settled.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM shown") } == 1)
        let changed = Schema(owner: "view", statements: ["CREATE TABLE shown (id INTEGER PRIMARY KEY, extra INTEGER)", "CREATE INDEX shown_extra ON shown (extra)"], derived: true)
        let reopened = try Store(folder: folder, schemas: [schema, changed])
        #expect(try reopened.read { try $0.pendingRebuilds() } == ["view"])
        let (kept, shown, found) = try reopened.read { db in
            (try String.fetchOne(db, sql: "SELECT body FROM notes"), try Int.fetchOne(db, sql: "SELECT count(*) FROM shown"), try db.tableExists("found"))
        }
        #expect(kept == "kept")
        #expect(shown == 0)
        #expect(!found)
        let dropped = try Store(folder: folder, schemas: [schema])
        let stillShown = try dropped.read { db in try db.tableExists("shown") }
        #expect(!stillShown)
        #expect(throws: StoreError.differentSchema) { try Store(folder: folder, schemas: [Schema(owner: "test", statements: schema.statements, derived: true)]) }
    }

    @Test func closingWaitsForReadsUnderWayAndRefusesLaterOnes() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        for _ in 0..<50 {
            let store = try Store(folder: folder, schemas: [schema])
            DispatchQueue.concurrentPerform(iterations: 9) { index in
                if index == 0 {
                    Thread.sleep(forTimeInterval: 0.005)
                    store.close()
                } else {
                    while (try? store.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM notes") }) != nil {}
                }
            }
            #expect(throws: (any Error).self) { try store.write { try $0.execute(sql: "INSERT INTO notes (body) VALUES ('late')") } }
        }
    }

    func filesHolding(_ text: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { try Data(contentsOf: $0).range(of: Data(text.utf8)) != nil }.map(\.lastPathComponent)
    }

    @Test func whatIsErasedLeavesEveryFileThoughAReadIsUnderWay() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(folder: folder, schemas: [schema])
        try store.write { try $0.execute(sql: "INSERT INTO notes (body) VALUES ('correct-horse')") }
        #expect(try filesHolding("correct-horse") == ["burrow.sqlite-wal"])
        let watcher = try DatabaseQueue(path: folder.appending(path: "burrow.sqlite").path)
        let (reading, started) = AsyncStream<Void>.makeStream()
        let reader = Task.detached {
            try store.read { db in
                let held = try Int.fetchOne(db, sql: "SELECT count(*) FROM notes")
                started.finish()
                while try watcher.read({ try Int.fetchOne($0, sql: "SELECT count(*) FROM notes") }) != 0 { Thread.sleep(forTimeInterval: 0.001) }
                return held
            }
        }
        for await _ in reading {}
        try store.erase { try $0.execute(sql: "DELETE FROM notes") }
        #expect(try filesHolding("correct-horse").isEmpty)
        #expect(try await reader.value == 1)
        try watcher.close()
        store.close()
    }

    @Test func whatAnOlderVersionDeletedIsGoneFromTheFileOnceOpened() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try Store(folder: folder, schemas: [schema]).close()
        let old = try DatabaseQueue(path: folder.appending(path: "burrow.sqlite").path)
        try old.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA secure_delete = OFF")
            try db.execute(sql: "PRAGMA user_version = 0")
            try db.execute(sql: "INSERT INTO notes (body) VALUES ('correct-horse'), ('kept')")
            try db.execute(sql: "DELETE FROM notes WHERE body = 'correct-horse'")
            try db.checkpoint(.truncate)
        }
        try old.close()
        try #require(try filesHolding("correct-horse") == ["burrow.sqlite"])
        let store = try Store(folder: folder, schemas: [schema])
        #expect(try filesHolding("correct-horse").isEmpty)
        #expect(try store.read { try String.fetchAll($0, sql: "SELECT body FROM notes") } == ["kept"])
        store.close()
    }

    @Test func aStoreFromBeforeOwnersIsRefused() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = try DatabaseQueue(path: folder.appending(path: "burrow.sqlite").path)
        try old.write { try $0.execute(sql: "CREATE TABLE burrow_schema (fingerprint TEXT NOT NULL)") }
        try old.close()
        #expect(throws: StoreError.differentSchema) { try Store(folder: folder, schemas: [schema]) }
    }

    @Test func fileSecretsAreOwnerOnly() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let secrets = SecretStorage.files.store(namespace: "default", folder: folder)
        #expect(try secrets.read("device") == nil)
        try secrets.write(Data("first".utf8), as: "device")
        try secrets.write(Data("second".utf8), as: "device")
        #expect(try secrets.read("device") == Data("second".utf8))
        let file = folder.appending(path: "secrets/default/device")
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        let folderPermissions = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions] as? Int
        #expect(folderPermissions == 0o700)
        try secrets.delete("device")
        #expect(try secrets.read("device") == nil)
    }

    @Test func aStoresFolderIsOwnerOnlyAlsoWhenItWasNot() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try Store(folder: folder, schemas: [schema]).close()
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test func memoryDevicesTalkUntilOneGoesOffline() async throws {
        let network = MemoryNetwork()
        let alice = PeerDevice(person: .random(), device: .random())
        let bob = PeerDevice(person: .random(), device: .random())
        let bobNode = network.node(for: bob)
        let link = try await network.node(for: alice).link(to: bob)
        let channel = try await link.open("sync")
        var bobLinks = bobNode.links.makeAsyncIterator()
        let bobLink = try #require(await bobLinks.next())
        #expect(bobLink.peer == alice)
        var aliceLinks = network.node(for: alice).links.makeAsyncIterator()
        #expect(try #require(await aliceLinks.next()).peer == bob)
        #expect(try await bobNode.link(to: alice) as AnyObject === bobLink as AnyObject)
        var incomingChannels = bobLink.incoming.makeAsyncIterator()
        let bobChannel = try #require(await incomingChannels.next())
        #expect(bobChannel.name == "sync")
        try await channel.send(Data("hello".utf8))
        var messages = bobChannel.messages.makeAsyncIterator()
        #expect(try await messages.next() == Data("hello".utf8))
        await network.setOnline(false, bob)
        await #expect(throws: ChannelError.closed) { try await messages.next() }
        await #expect(throws: ChannelError.unreachable) { try await network.node(for: alice).link(to: bob) }
    }
}
