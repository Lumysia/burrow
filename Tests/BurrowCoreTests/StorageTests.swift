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
        try store.database.write { try $0.execute(sql: "INSERT INTO notes (body) VALUES ('kept')") }
        let reopened = try Store(folder: folder, schemas: [schema])
        #expect(try reopened.database.read { try String.fetchOne($0, sql: "SELECT body FROM notes") } == "kept")
        let changed = Schema(owner: "test", statements: schema.statements + ["CREATE INDEX notes_body ON notes (body)"])
        #expect(throws: StoreError.differentSchema) { try Store(folder: folder, schemas: [changed]) }
        let other = Schema(owner: "other", statements: ["CREATE TABLE marks (id INTEGER PRIMARY KEY)"])
        #expect(Store.fingerprint([schema, other]) == Store.fingerprint([other, schema]))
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
        #expect(try await messages.next() == nil)
        await #expect(throws: ChannelError.unreachable) { try await network.node(for: alice).link(to: bob) }
    }
}
