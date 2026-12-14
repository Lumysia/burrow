import BurrowCore
import Foundation
import GRDB

struct Registry: Sendable {
    private(set) var kinds: [KindName: KindDescriptor] = [:]

    static let largestValue = SignedEntry.bodyBytes / 2 - 4 * 1024

    mutating func register(_ descriptors: [KindDescriptor], _ db: Database) throws -> Result<Void, BurrowError> {
        for descriptor in descriptors {
            if let existing = kinds[descriptor.name], existing != descriptor { return .failure(.invalid) }
            guard descriptor.maximumBytes > 0 else { return .failure(.invalid) }
            if case .status(.ownFriendsAndGroups, _) = descriptor.category { return .failure(.invalid) }
            guard descriptor.maximumBytes <= Self.largestValue else { return .failure(.tooLarge(limit: Self.largestValue)) }
            let identity = Self.identity(of: descriptor)
            if let stored = try String.fetchOne(db, sql: "SELECT identity FROM sync_kinds WHERE name = ?", arguments: [descriptor.name.rawValue]), stored != identity {
                return .failure(.invalid)
            }
        }
        for descriptor in descriptors {
            try db.execute(sql: "INSERT OR IGNORE INTO sync_kinds (name, identity) VALUES (?, ?)", arguments: [descriptor.name.rawValue, Self.identity(of: descriptor)])
            kinds[descriptor.name] = descriptor
        }
        return .success(())
    }

    func record(_ name: KindName) -> Result<(MergeRule, Readers), BurrowError> {
        guard let descriptor = kinds[name] else { return .failure(.unregisteredKind(name)) }
        guard case .record(let rule, let readers) = descriptor.category else { return .failure(.wrongCategory(name)) }
        return .success((rule, readers))
    }

    func message(_ name: KindName) -> Result<KindDescriptor, BurrowError> {
        guard let descriptor = kinds[name] else { return .failure(.unregisteredKind(name)) }
        guard case .message = descriptor.category else { return .failure(.wrongCategory(name)) }
        return .success(descriptor)
    }

    static func identity(of descriptor: KindDescriptor) -> String {
        switch descriptor.category {
        case .record(let rule, let readers): "record \(rule.rawValue) \(readers.rawValue)"
        case .message: "message"
        case .status(let readers, _): "status \(readers.rawValue)"
        }
    }
}
