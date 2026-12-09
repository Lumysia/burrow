import Foundation
import XCTest

final class TestDefaultsTests: XCTestCase {
    func testNoTestMakesASuiteAnotherWay() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try XCTUnwrap(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil))
        let allowed: Set = ["TestDefaults.swift", "TestDefaultsTests.swift"]
        var offenders: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" && !allowed.contains(url.lastPathComponent) {
            if try String(contentsOf: url, encoding: .utf8).contains("UserDefaults(suiteName:") { offenders.append(url.lastPathComponent) }
        }
        XCTAssertEqual(offenders, [], "use TestDefaults.make, a suite with a plain name stays in ~/Library/Preferences")
    }
}
