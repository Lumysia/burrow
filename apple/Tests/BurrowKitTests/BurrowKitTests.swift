import XCTest
@testable import BurrowKit

final class BurrowKitTests: XCTestCase {
    func testAPersonKeepsTheirIdentityAndCode() throws {
        let person = BurrowIdentity.generate()
        let again = try BurrowIdentity.fromRoot(root: person.root())
        XCTAssertEqual(again.id(), person.id())
        XCTAssertEqual(try BurrowIdentity.fromRecoveryPhrase(phrase: person.recoveryPhrase()).id(), person.id())
        XCTAssertEqual(try personFriendCode(id: person.id()), person.friendCode())
    }

    func testAnInviteNamesThePersonAndTheirDevice() async throws {
        let person = BurrowIdentity.generate()
        let device = BurrowDevice.generate()
        XCTAssertEqual(try BurrowDevice.fromSecret(secret: device.secret()).endpoint(), device.endpoint())
        let node = try await BurrowNode.start(device: device, list: person.firstList(device: device, label: "Phone"), saved: nil, network: BurrowNetwork(relays: [], nostr: []), data: nil, storage: nil)
        let invite = readInvite(link: try XCTUnwrap(node.invite(scheme: "burrow-test")))
        XCTAssertEqual(invite?.person, person.id())
        XCTAssertEqual(invite?.device, device.endpoint())
        XCTAssertNil(readInvite(link: "burrow-test://friend/nope"))
        await node.close()
    }

    func testTheKeeperChangesTheDeviceList() throws {
        let person = BurrowIdentity.generate()
        let phone = BurrowDevice.generate()
        let laptop = BurrowDevice.generate()
        let first = person.firstList(device: phone, label: "Phone")
        XCTAssertEqual(first.devices().map(\.label), ["Phone"])
        let renamed = try person.renameDevice(list: first, endpoint: phone.endpoint(), label: "Old phone")
        XCTAssertEqual(renamed.devices().map(\.label), ["Old phone"])
        XCTAssertGreaterThan(renamed.version(), first.version())
        XCTAssertThrowsError(try BurrowIdentity.generate().removeDevice(list: renamed, endpoint: laptop.endpoint()))
        XCTAssertEqual(try BurrowDeviceList.fromBytes(bytes: renamed.bytes()).person(), person.id())
    }

    func testRoomSecrets() async throws {
        XCTAssertEqual(newRoomSecret().count, 32)
        let secret = try await roomSecret(topic: "kart", passphrase: "Blue Shell")
        let again = try await roomSecret(topic: "kart", passphrase: "  blue   shell ")
        XCTAssertEqual(secret, again)
        let other = try await roomSecret(topic: "golf", passphrase: "blue shell")
        XCTAssertNotEqual(secret, other)
    }

    func testAnAppSetsUpOnceAndOpensReadyAfter() async throws {
        let storage = Memory()
        let config = BurrowConfig(network: BurrowNetwork(relays: [], nostr: [], mailRelays: []))
        guard case .needsSetup(let setup) = try await openBurrow(storage: storage, events: Quiet(), config: config) else {
            return XCTFail("a fresh storage needs setup")
        }
        let done = try await setup.create(label: "Phone")
        XCTAssertEqual(done.recoveryPhrase.split(separator: " ").count, 24)
        let me = try done.burrow.me()
        XCTAssertTrue(me.keeper && me.holdsRoot)
        try await done.burrow.close()
        XCTAssertNotNil(storage.values["v1/root"])
        guard case .ready(let again) = try await openBurrow(storage: storage, events: Quiet(), config: config) else {
            return XCTFail("a set-up storage opens ready")
        }
        XCTAssertEqual(try again.me().person, me.person)
        try await again.close()
    }

    func testStateFilesRoundTripInApplicationSupport() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let storage = try AppleStorage(service: "burrow-test", folder: folder)
        try storage.put(key: "v1/inbox/someone/0", value: Data([1, 2, 3]), kind: .state)
        XCTAssertEqual(try storage.get(key: "v1/inbox/someone/0"), Data([1, 2, 3]))
        try storage.delete(key: "v1/inbox/someone/0")
        XCTAssertNil(try storage.get(key: "v1/inbox/someone/0"))
        XCTAssertThrowsError(try storage.get(key: "../outside"))
        try? FileManager.default.removeItem(at: folder)

        let files = try AppleStorage(service: "burrow-test-files", folder: folder, secrets: .files)
        try files.put(key: "v1/device", value: Data([9]), kind: .secret)
        XCTAssertEqual(try files.get(key: "v1/device"), Data([9]))
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("v1/device").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        try files.clear()
        XCTAssertNil(try files.get(key: "v1/device"))
        try? FileManager.default.removeItem(at: folder)
    }
}

final class Memory: BurrowStorage, @unchecked Sendable {
    var values: [String: Data] = [:]
    private let lock = NSLock()

    func get(key: String) throws -> Data? {
        lock.withLock { values[key] }
    }

    func put(key: String, value: Data, kind: StorageKind) throws {
        lock.withLock { values[key] = value }
    }

    func delete(key: String) throws {
        _ = lock.withLock { values.removeValue(forKey: key) }
    }

    func clear() throws {
        lock.withLock { values.removeAll() }
    }
}

final class Quiet: BurrowEvents, @unchecked Sendable {
    func event(event: BurrowEvent) {}
}
