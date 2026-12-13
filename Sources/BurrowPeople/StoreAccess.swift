import BurrowCore
import Foundation
import GRDB

extension Store {
    func reading<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        do { return try database.read(body) } catch { throw Self.failure(error) }
    }

    func writing<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        do { return try database.write(body) } catch { throw Self.failure(error) }
    }

    private static func failure(_ error: any Error) -> BurrowError {
        (error as? BurrowError) ?? .store(.unreadable(String(describing: error)))
    }
}

extension SecretStore {
    func reading(_ name: String) throws(BurrowError) -> Data? {
        do { return try read(name) } catch { throw .store(.unreadable(String(describing: error))) }
    }

    func writing(_ secret: Data, as name: String) throws(BurrowError) {
        do { try write(secret, as: name) } catch { throw .store(.unreadable(String(describing: error))) }
    }

    func deleting(_ name: String) throws(BurrowError) {
        do { try delete(name) } catch { throw .store(.unreadable(String(describing: error))) }
    }
}
