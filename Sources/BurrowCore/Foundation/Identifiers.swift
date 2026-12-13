import Foundation

public protocol IdentifierKind: Sendable {}

public enum PersonKind: IdentifierKind {}
public enum DeviceKind: IdentifierKind {}
public enum GroupKind: IdentifierKind {}
public enum MomentKind: IdentifierKind {}
public enum RoomKind: IdentifierKind {}
public enum FileKind: IdentifierKind {}

public typealias PersonID = Identifier<PersonKind>
public typealias DeviceID = Identifier<DeviceKind>
public typealias GroupID = Identifier<GroupKind>
public typealias MomentID = Identifier<MomentKind>
public typealias RoomID = Identifier<RoomKind>
public typealias FileID = Identifier<FileKind>

public struct Identifier<Kind: IdentifierKind>: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    package static var byteCount: Int { 32 }

    public let bytes: Data

    package init(bytes: Data) throws(WireError) {
        guard bytes.count == Self.byteCount else { throw .malformed }
        self.bytes = Data(bytes)
    }

    package static func random() -> Self {
        try! Self(bytes: Randomness.bytes(byteCount))
    }

    public init?(_ text: String) {
        guard let bytes = Base32.decode(text), let id = try? Self(bytes: bytes) else { return nil }
        self = id
    }

    public var description: String { Base32.encode(bytes) }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
    }

    public init(from decoder: any Decoder) throws {
        let bytes = try decoder.singleValueContainer().decode(Data.self)
        do { try self.init(bytes: bytes) } catch { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "identifier length")) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(bytes)
    }
}

public enum Scope: Hashable, Sendable, Codable {
    case own
    case pair(PersonID)
    case group(GroupID)
}

public struct MessageID: Hashable, Sendable, Codable {
    public let scope: Scope
    public let author: DeviceID
    public let sequence: UInt64

    package init(scope: Scope, author: DeviceID, sequence: UInt64) {
        self.scope = scope
        self.author = author
        self.sequence = sequence
    }
}

public struct FriendCode: Hashable, Sendable, CustomStringConvertible {
    package static let characters = 16
    static let groupLength = 4

    public let text: String

    public init(_ person: PersonID) {
        text = String(Base32.encode(person.bytes).uppercased().prefix(Self.characters))
    }

    public init?(_ typed: String) {
        let compact = Base32.normalized(typed.filter { !$0.isWhitespace && $0 != "-" })
        guard compact.count == Self.characters, Base32.decode(compact) != nil else { return nil }
        text = compact.uppercased()
    }

    public func matches(_ person: PersonID) -> Bool { FriendCode(person) == self }

    public var shortCode: String { grouped(text.prefix(Self.groupLength * 2)) }

    public var description: String { grouped(text[...]) }

    private func grouped(_ characters: Substring) -> String {
        stride(from: 0, to: characters.count, by: Self.groupLength).map { start in
            let from = characters.index(characters.startIndex, offsetBy: start)
            return String(characters[from..<characters.index(from, offsetBy: Self.groupLength)])
        }.joined(separator: "-")
    }
}

extension PersonID {
    public var friendCode: FriendCode { FriendCode(self) }
}
