import Foundation

public enum MergeRule: String, Hashable, Sendable, Codable, CaseIterable {
    case latestPerKey
    case addRemoveSet
    case growOnlySet
    case perDevice
    case maximum
}

public enum Readers: String, Hashable, Comparable, Sendable, Codable, CaseIterable {
    case own
    case ownAndFriends
    case ownFriendsAndGroups

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.reach < rhs.reach }

    private var reach: Int {
        switch self {
        case .own: 0
        case .ownAndFriends: 1
        case .ownFriendsAndGroups: 2
        }
    }
}

public enum Retention: Hashable, Sendable, Codable {
    case forever
    case days(Int)
}

public enum MessageReader: String, Hashable, Sendable, Codable {
    case person
    case app
}

public struct KindDescriptor: Hashable, Sendable, Codable {
    public enum Category: Hashable, Sendable, Codable {
        case record(MergeRule, Readers)
        case message(version: UInt32, reader: MessageReader = .person)
        case status(Readers, expiry: Duration)
    }

    public let name: KindName
    public let category: Category
    public let maximumBytes: Int
    public let retention: Retention

    public init(name: KindName, category: Category, maximumBytes: Int, retention: Retention) {
        self.name = name
        self.category = category
        self.maximumBytes = maximumBytes
        self.retention = retention
    }

    package var isReadByApp: Bool {
        if case .message(_, .app) = category { true } else { false }
    }
}

public protocol DataKind: Sendable {
    var descriptor: KindDescriptor { get }
}

public typealias Storable = Codable & Hashable & Sendable

public struct LatestRecords<Key: Storable, Value: Storable>: DataKind {
    public let descriptor: KindDescriptor

    public init(_ name: KindName, readers: Readers, maximumBytes: Int, retention: Retention = .forever) {
        descriptor = KindDescriptor(name: name, category: .record(.latestPerKey, readers), maximumBytes: maximumBytes, retention: retention)
    }
}

public struct RecordSet<Element: Storable>: DataKind {
    public let descriptor: KindDescriptor

    public init(_ name: KindName, readers: Readers, maximumBytes: Int, retention: Retention = .forever) {
        descriptor = KindDescriptor(name: name, category: .record(.addRemoveSet, readers), maximumBytes: maximumBytes, retention: retention)
    }
}

public struct GrowingSet<Element: Storable>: DataKind {
    public let descriptor: KindDescriptor

    public init(_ name: KindName, readers: Readers, maximumBytes: Int, retention: Retention = .forever) {
        descriptor = KindDescriptor(name: name, category: .record(.growOnlySet, readers), maximumBytes: maximumBytes, retention: retention)
    }
}

public struct PerDeviceRecords<Value: Storable>: DataKind {
    public let descriptor: KindDescriptor

    public init(_ name: KindName, readers: Readers, maximumBytes: Int, retention: Retention = .forever) {
        descriptor = KindDescriptor(name: name, category: .record(.perDevice, readers), maximumBytes: maximumBytes, retention: retention)
    }
}

public struct MaximumRecords<Key: Storable>: DataKind {
    public let descriptor: KindDescriptor

    public init(_ name: KindName, readers: Readers, maximumBytes: Int, retention: Retention = .forever) {
        descriptor = KindDescriptor(name: name, category: .record(.maximum, readers), maximumBytes: maximumBytes, retention: retention)
    }
}

public struct StatusKind<Value: Storable>: DataKind {
    public let descriptor: KindDescriptor

    public init(_ name: KindName, readers: Readers, expiry: Duration, maximumBytes: Int) {
        descriptor = KindDescriptor(name: name, category: .status(readers, expiry: expiry), maximumBytes: maximumBytes, retention: .forever)
    }
}

public enum DecodedPayload<Payload: Sendable>: Sendable {
    case value(Payload)
    case newerVersion(UInt32)
    case otherKind
    case malformed
}

public struct MessageKind<Payload: Storable>: DataKind {
    public let descriptor: KindDescriptor

    public init(_ name: KindName, version: UInt32, reader: MessageReader = .person, maximumBytes: Int, retention: Retention = .forever) {
        descriptor = KindDescriptor(name: name, category: .message(version: version, reader: reader), maximumBytes: maximumBytes, retention: retention)
    }

    public var version: UInt32 {
        guard case .message(let version, _) = descriptor.category else { preconditionFailure("message kinds carry a version") }
        return version
    }

    public func payload(_ value: Payload) throws(BurrowError) -> AppPayload {
        let bytes = try Wire.encode(value)
        guard bytes.count <= descriptor.maximumBytes else { throw .tooLarge(limit: descriptor.maximumBytes) }
        return AppPayload(kind: descriptor.name, version: version, bytes: bytes)
    }

    public func decode(_ payload: AppPayload) -> DecodedPayload<Payload> {
        guard payload.kind == descriptor.name else { return .otherKind }
        guard payload.version <= version else { return .newerVersion(payload.version) }
        guard let value = try? Wire.decode(Payload.self, from: payload.bytes, limit: descriptor.maximumBytes) else { return .malformed }
        return .value(value)
    }
}

public struct StatusEntry<Value: Sendable>: Sendable {
    public let peer: PeerDevice
    public let key: String
    public let value: Value
    public let updated: Date

    public init(peer: PeerDevice, key: String, value: Value, updated: Date) {
        self.peer = peer
        self.key = key
        self.value = value
        self.updated = updated
    }
}
