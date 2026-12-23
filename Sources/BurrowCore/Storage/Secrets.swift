import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(Security)
import Security
#endif

public enum SecretStorage: Sendable, Hashable {
    case files
    #if canImport(Security)
    case keychain(accessGroup: String?)
    #endif
}

package enum SecretError: Error, Equatable, Sendable {
    case unavailable(String)
}

package protocol SecretStore: Sendable {
    func read(_ name: String) throws(SecretError) -> Data?
    func write(_ secret: Data, as name: String) throws(SecretError)
    func delete(_ name: String) throws(SecretError)
    /// Deletes every secret in this store's namespace.
    func deleteAll() throws(SecretError)
}

extension SecretStorage {
    package func store(namespace: String, folder: URL) -> any SecretStore {
        switch self {
        case .files:
            FileSecrets(folder: folder.appending(path: "secrets").appending(path: namespace))
        #if canImport(Security)
        case .keychain(let accessGroup):
            KeychainSecrets(service: "burrow.\(namespace)", accessGroup: accessGroup)
        #endif
        }
    }
}

package struct FileSecrets: SecretStore {
    let folder: URL

    package func read(_ name: String) throws(SecretError) -> Data? {
        let file = folder.appending(path: name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do { return try Data(contentsOf: file) } catch { throw .unavailable(String(describing: error)) }
    }

    package func write(_ secret: Data, as name: String) throws(SecretError) {
        let file = folder.appending(path: name)
        let temporary = folder.appending(path: ".\(name).\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        } catch {
            throw .unavailable(String(describing: error))
        }
        guard FileManager.default.createFile(atPath: temporary.path, contents: secret, attributes: [.posixPermissions: 0o600]) else {
            throw .unavailable("cannot create \(temporary.lastPathComponent)")
        }
        guard Self.flush(temporary), rename(temporary.path, file.path) == 0, Self.flush(folder) else {
            defer { try? FileManager.default.removeItem(at: temporary) }
            throw .unavailable("cannot replace \(name): errno \(errno)")
        }
    }

    private static func flush(_ url: URL) -> Bool {
        let file = open(url.path, O_RDONLY)
        guard file >= 0 else { return false }
        defer { close(file) }
        return fsync(file) == 0
    }

    package func delete(_ name: String) throws(SecretError) {
        let file = folder.appending(path: name)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do { try FileManager.default.removeItem(at: file) } catch { throw .unavailable(String(describing: error)) }
    }

    package func deleteAll() throws(SecretError) {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        do { try FileManager.default.removeItem(at: folder) } catch { throw .unavailable(String(describing: error)) }
    }
}

#if canImport(Security)
package struct KeychainSecrets: SecretStore {
    let service: String
    let accessGroup: String?

    private func query(_ name: String) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: name,
            kSecAttrSynchronizable: false,
            kSecUseDataProtectionKeychain: true,
        ]
        if let accessGroup { query[kSecAttrAccessGroup] = accessGroup }
        return query
    }

    package func read(_ name: String) throws(SecretError) -> Data? {
        var query = query(name)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw .unavailable("OSStatus \(status)") }
        return data
    }

    package func write(_ secret: Data, as name: String) throws(SecretError) {
        let update = SecItemUpdate(query(name) as CFDictionary, [kSecValueData: secret] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw .unavailable("OSStatus \(update)") }
        var query = query(name)
        query[kSecValueData] = secret
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw .unavailable("OSStatus \(status)") }
    }

    package func delete(_ name: String) throws(SecretError) {
        let status = SecItemDelete(query(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .unavailable("OSStatus \(status)") }
    }

    package func deleteAll() throws(SecretError) {
        var everything = query("")
        everything[kSecAttrAccount] = nil
        let status = SecItemDelete(everything as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .unavailable("OSStatus \(status)") }
    }
}
#endif
