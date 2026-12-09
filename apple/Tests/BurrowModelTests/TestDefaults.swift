import Foundation

enum TestDefaults {
    static func make(_ label: String) -> UserDefaults { suite(label).defaults }

    static func suite(_ label: String) -> (name: String, defaults: UserDefaults) {
        let name = folder + "/" + label + "-" + UUID().uuidString
        return (name, UserDefaults(suiteName: name)!)
    }

    static let folder: String = {
        let path = NSTemporaryDirectory() + "burrow-test-defaults-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        atexit { try? FileManager.default.removeItem(atPath: TestDefaults.folder) }
        return path
    }()
}
