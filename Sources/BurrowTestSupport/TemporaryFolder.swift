import Foundation

package final class TemporaryFolder: Sendable {
    package let url: URL

    package init(_ name: String) {
        url = Self.ofThisProcess.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    private static let prefix = "burrow-run-"

    private static let ofThisProcess: URL = {
        removeLeftBehind()
        atexit { try? FileManager.default.removeItem(at: TemporaryFolder.ofThisProcess) }
        return FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())", isDirectory: true)
    }()

    private static func removeLeftBehind() {
        let temporary = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? [] where name.hasPrefix(prefix) {
            guard let process = pid_t(name.dropFirst(prefix.count)), process > 0 else { continue }
            let isGone = kill(process, 0) == -1 && errno == ESRCH
            if isGone || process == getpid() { try? FileManager.default.removeItem(at: temporary.appendingPathComponent(name)) }
        }
    }
}
