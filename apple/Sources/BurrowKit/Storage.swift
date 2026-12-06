import Foundation
import Security

public enum SecretPlace: Sendable {
    case keychain
    case files
}

public final class AppleStorage: BurrowStorage, @unchecked Sendable {
    private let service: String
    private let folder: URL
    private let secrets: SecretPlace

    public init(service: String = "burrow", folder: URL? = nil, secrets: SecretPlace = .keychain) throws {
        self.service = service
        self.secrets = secrets
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var folder = folder ?? support.appendingPathComponent(service, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        self.folder = folder
    }

    public func get(key: String) throws -> Data? {
        let file = try path(key)
        guard FileManager.default.fileExists(atPath: file.path) else { return try readSecret(key) }
        do {
            return try Data(contentsOf: file)
        } catch {
            throw StorageError.Failed(reason: "\(key): \(error.localizedDescription)")
        }
    }

    public func put(key: String, value: Data, kind: StorageKind) throws {
        switch kind {
        case .secret where secrets == .keychain:
            try writeSecret(key, value)
        case .secret, .state:
            try writeFile(key, value)
        }
    }

    public func delete(key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StorageError.Failed(reason: "\(key): keychain \(status)")
        }
        let file = try path(key)
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                throw StorageError.Failed(reason: "\(key): \(error.localizedDescription)")
            }
        }
    }

    public func clear() throws {
        let status = SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StorageError.Failed(reason: "keychain \(status)")
        }
        let stored = folder.appendingPathComponent("v1", isDirectory: true)
        if FileManager.default.fileExists(atPath: stored.path) {
            do {
                try FileManager.default.removeItem(at: stored)
            } catch {
                throw StorageError.Failed(reason: "v1: \(error.localizedDescription)")
            }
        }
    }

    private func query(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private func readSecret(_ key: String) throws -> Data? {
        var search = query(key)
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &found)
        switch status {
        case errSecSuccess:
            return found as? Data
        case errSecItemNotFound:
            return nil
        default:
            throw StorageError.Failed(reason: "\(key): keychain \(status)")
        }
    }

    private func writeSecret(_ key: String, _ value: Data) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query(key) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(key).merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw StorageError.Failed(reason: "\(key): keychain \(status)")
        }
    }

    private func path(_ key: String) throws -> URL {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        let fine = !parts.isEmpty && parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        }
        guard fine else { throw StorageError.Failed(reason: "not a storage key: \(key)") }
        return parts.reduce(folder) { $0.appendingPathComponent(String($1)) }
    }

    private func writeFile(_ key: String, _ value: Data) throws {
        let file = try path(key)
        let dir = file.deletingLastPathComponent()
        let partial = dir.appendingPathComponent(".\(file.lastPathComponent).part")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            FileManager.default.createFile(
                atPath: partial.path,
                contents: nil,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication, .posixPermissions: 0o600]
            )
            let handle = try FileHandle(forWritingTo: partial)
            try handle.write(contentsOf: value)
            try handle.synchronize()
            try handle.close()
            guard rename(partial.path, file.path) == 0 else {
                throw StorageError.Failed(reason: "\(key): rename failed (\(errno))")
            }
        } catch let error as StorageError {
            throw error
        } catch {
            throw StorageError.Failed(reason: "\(key): \(error.localizedDescription)")
        }
    }
}
