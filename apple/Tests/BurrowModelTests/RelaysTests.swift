import XCTest
@testable import BurrowModel

@MainActor final class RelaysTests: XCTestCase {
    private var folder: URL!
    private let defaults: [Relays.Kind: [String]] = [.relay: ["https://one.example/", "https://two.example/"], .board: ["wss://board.example"], .pkarr: ["https://pkarr.example"]]

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private var file: URL { folder.appendingPathComponent("relays.json") }

    func testNoFileMeansBurrowsDefaults() {
        let relays = Relays(file: file, defaults: defaults)
        XCTAssertEqual(relays.list(.relay), defaults[.relay])
        XCTAssertTrue(relays.usesDefaults(.relay))
        XCTAssertNil(relays.network.relays)
        XCTAssertNil(relays.network.nostr)
        XCTAssertNil(relays.network.pkarr)
    }

    func testAChangedListIsKeptAndBackToTheDefaultsRemovesTheFile() {
        let relays = Relays(file: file, defaults: defaults)
        relays.set(["https://one.example/", "https://mine.example"], .relay)
        XCTAssertEqual(Relays(file: file, defaults: defaults).list(.relay), ["https://one.example/", "https://mine.example"])
        XCTAssertTrue(relays.isDefault("https://one.example", .relay), "a trailing slash is the same address")
        XCTAssertFalse(relays.isDefault("https://mine.example", .relay))
        relays.set([], .board)
        XCTAssertEqual(relays.network.nostr, [], "no boards: the DHT only")
        relays.set(["https://pkarr.example", "https://mine.example"], .pkarr)
        XCTAssertEqual(Relays(file: file, defaults: defaults).list(.pkarr), ["https://pkarr.example", "https://mine.example"])
        relays.set(["https://pkarr.example/"], .pkarr)
        XCTAssertNil(relays.network.pkarr, "back to the defaults")
        relays.set(["https://ONE.example", "https://two.example"], .relay)
        relays.set(["wss://board.example/"], .board)
        XCTAssertTrue(relays.usesDefaults(.relay))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTheLastRelayStaysButBoardsMayAllGo() {
        let relays = Relays(file: file, defaults: defaults)
        XCTAssertTrue(relays.canRemove(.relay))
        relays.set(["https://one.example/"], .relay)
        XCTAssertFalse(relays.canRemove(.relay))
        relays.set(["wss://board.example"], .board)
        XCTAssertTrue(relays.canRemove(.board))
        relays.set(["https://pkarr.example"], .pkarr)
        XCTAssertTrue(relays.canRemove(.pkarr))
    }

    func testOnlyHttpsRelaysAndPkarrRelaysAndWssBoards() {
        XCTAssertEqual(Relays.address("  https://relay.example ", .relay), "https://relay.example")
        XCTAssertNil(Relays.address("http://relay.example", .relay))
        XCTAssertNil(Relays.address("relay.example", .relay))
        XCTAssertNil(Relays.address("https://relay.example", .board))
        XCTAssertEqual(Relays.address("wss://nos.lol", .board), "wss://nos.lol")
        XCTAssertEqual(Relays.address("https://pkarr.pubky.app", .pkarr), "https://pkarr.pubky.app")
        XCTAssertNil(Relays.address("wss://nos.lol", .pkarr))
    }

    func testAnUnreadableFileFallsBackToTheDefaults() throws {
        try Data(#"{"relays":["relay.example"],"boards":["wss://b.example"]}"#.utf8).write(to: file)
        let relays = Relays(file: file, defaults: defaults)
        XCTAssertTrue(relays.usesDefaults(.relay))
        XCTAssertEqual(relays.list(.board), ["wss://b.example"])
    }
}
