import Foundation
import GRDB

extension BurrowError {
    package init(storing error: any Error) {
        self = (error as? BurrowError) ?? .store(StoreError(error))
    }
}

extension Store {
    package func reading<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        do { return try read(body) } catch { throw BurrowError(storing: error) }
    }

    package func writing<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        do { return try write(body) } catch { throw BurrowError(storing: error) }
    }

    package func erasing(_ body: (Database) throws -> Void) throws(BurrowError) {
        do { try erase(body) } catch { throw BurrowError(storing: error) }
    }
}

extension SecretStore {
    package func reading(_ name: String) throws(BurrowError) -> Data? {
        do { return try read(name) } catch { throw BurrowError(storing: error) }
    }

    package func writing(_ secret: Data, as name: String) throws(BurrowError) {
        do { try write(secret, as: name) } catch { throw BurrowError(storing: error) }
    }

    package func deleting(_ name: String) throws(BurrowError) {
        do { try delete(name) } catch { throw BurrowError(storing: error) }
    }
}
