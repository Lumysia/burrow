import XCTest
@testable import BurrowModel

@MainActor final class FriendsLogTests: XCTestCase {
    func testTheLogGoesToTheAppsLogFolder() {
        let folder = AppFolders.logs(bundle: .main)
        #if os(macOS)
        XCTAssertEqual(folder.deletingLastPathComponent().lastPathComponent, "Logs")
        XCTAssertEqual(folder.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, "Library")
        #else
        XCTAssertEqual(folder, AppFolders.data(bundle: .main))
        #endif
    }

    func testBurrowsLogStartsOnceInItsFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let friends = Friends(look: .test, relays: Relays(file: folder.appendingPathComponent("relays.json")), folder: folder, logFolder: folder,
                              defaults: TestDefaults.make("log"))
        friends.startBurrowLog()
        friends.startBurrowLog()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "the folder is made for it")
    }
}
