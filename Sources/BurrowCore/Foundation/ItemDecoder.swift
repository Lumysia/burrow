import Foundation
import SwiftCBOR

struct ItemDecoder: Decoder {
    let item: CBOR
    let codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    static func value<T: Decodable>(_ type: T.Type, from item: CBOR, at path: [any CodingKey] = []) throws -> T {
        if let value = try primitive(type, from: item, at: path) { return value }
        if let unordered = T.self as? any UnorderedDecodable.Type, let value = try unordered.decodeUnordered(from: item, at: path) {
            guard let typed = value as? T else { throw mismatch(type, path) }
            return typed
        }
        return try T(from: ItemDecoder(item: item, codingPath: path))
    }

    static func primitive<T>(_ type: T.Type, from item: CBOR, at path: [any CodingKey]) throws -> T? {
        let value: Any?
        switch type {
        case is Data.Type:
            guard case .byteString(let bytes) = item else { throw mismatch(type, path) }
            value = Data(bytes)
        case is Bool.Type:
            guard case .boolean(let bool) = item else { throw mismatch(type, path) }
            value = bool
        case is String.Type:
            guard case .utf8String(let string) = item else { throw mismatch(type, path) }
            value = string
        case is Double.Type:
            value = try floating(item, path) as Double
        case is Float.Type:
            guard let float = Float(exactly: try floating(item, path)) else { throw mismatch(type, path) }
            value = float
        case let integer as any FixedWidthInteger.Type:
            value = try Self.integer(integer, from: item, at: path)
        default:
            return nil
        }
        guard let typed = value as? T else { throw mismatch(type, path) }
        return typed
    }

    static func integer<I: FixedWidthInteger>(_ type: I.Type, from item: CBOR, at path: [any CodingKey]) throws -> I {
        switch item {
        case .unsignedInt(let unsigned):
            if let value = I(exactly: unsigned) { return value }
        case .negativeInt(let magnitude):
            if I.isSigned, let magnitude = I(exactly: magnitude) { return -1 - magnitude }
        default:
            break
        }
        throw mismatch(type, path)
    }

    private static func floating(_ item: CBOR, _ path: [any CodingKey]) throws -> Double {
        switch item {
        case .double(let double): double
        case .float(let float), .half(let float): Double(float)
        default: throw mismatch(Double.self, path)
        }
    }

    static func mismatch(_ type: Any.Type, _ path: [any CodingKey]) -> DecodingError {
        .typeMismatch(type, .init(codingPath: path, debugDescription: "unexpected CBOR item"))
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard case .map(let map) = item else { throw Self.mismatch([String: Any].self, codingPath) }
        var entries: [String: CBOR] = [:]
        for (key, value) in map {
            guard case .utf8String(let name) = key else { throw Self.mismatch(String.self, codingPath) }
            entries[name] = value
        }
        return KeyedDecodingContainer(KeyedItemDecoder(entries: entries, codingPath: codingPath))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        guard case .array(let items) = item else { throw Self.mismatch([Any].self, codingPath) }
        return UnkeyedItemDecoder(items: items, codingPath: codingPath)
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        SingleItemDecoder(item: item, codingPath: codingPath)
    }
}

protocol UnorderedDecodable {
    static func decodeUnordered(from item: CBOR, at path: [any CodingKey]) throws -> Self?
}

extension Set: UnorderedDecodable where Element: Decodable {
    static func decodeUnordered(from item: CBOR, at path: [any CodingKey]) throws -> Self? {
        guard case .array(let items) = item else { throw ItemDecoder.mismatch(Self.self, path) }
        try ItemDecoder.requireStrictOrder(items, path)
        return Set(try items.enumerated().map { try ItemDecoder.value(Element.self, from: $1, at: path + [ItemKey(index: $0)]) })
    }
}

extension Dictionary: UnorderedDecodable where Key: Decodable, Value: Decodable {
    static func decodeUnordered(from item: CBOR, at path: [any CodingKey]) throws -> Self? {
        if Key.self == String.self { return nil }
        guard case .array(let items) = item, items.count.isMultiple(of: 2) else { throw ItemDecoder.mismatch(Self.self, path) }
        let keys = stride(from: 0, to: items.count, by: 2).map { items[$0] }
        try ItemDecoder.requireStrictOrder(keys, path)
        var result: Self = [:]
        for index in stride(from: 0, to: items.count, by: 2) {
            let key = try ItemDecoder.value(Key.self, from: items[index], at: path + [ItemKey(index: index)])
            result[key] = try ItemDecoder.value(Value.self, from: items[index + 1], at: path + [ItemKey(index: index + 1)])
        }
        guard result.count == keys.count else { throw ItemDecoder.mismatch(Self.self, path) }
        return result
    }
}

extension ItemDecoder {
    static func requireStrictOrder(_ items: [CBOR], _ path: [any CodingKey]) throws {
        for (earlier, later) in zip(items, items.dropFirst()) where !CBOR.canonicalOrder(earlier, later) {
            throw DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "unordered or repeated elements"))
        }
    }
}

struct KeyedItemDecoder<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let entries: [String: CBOR]
    let codingPath: [any CodingKey]

    var allKeys: [Key] { entries.keys.compactMap { Key(stringValue: $0) } }

    func contains(_ key: Key) -> Bool { entries[key.stringValue] != nil }

    func decodeNil(forKey key: Key) throws -> Bool { try item(key) == .null }
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try value(type, key) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try value(type, key) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try value(type, key) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try value(type, key) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try value(type, key) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try value(type, key) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try value(type, key) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try value(type, key) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try value(type, key) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try value(type, key) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try value(type, key) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try value(type, key) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try value(type, key) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try value(type, key) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try value(type, key) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        try decoder(key).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        try decoder(key).unkeyedContainer()
    }

    func superDecoder() throws -> any Decoder { try decoder(ItemKey("super")) }

    func superDecoder(forKey key: Key) throws -> any Decoder { try decoder(key) }

    private func item(_ key: some CodingKey) throws -> CBOR {
        guard let item = entries[key.stringValue] else {
            throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "missing key"))
        }
        return item
    }

    private func value<T: Decodable>(_ type: T.Type, _ key: Key) throws -> T {
        try ItemDecoder.value(type, from: item(key), at: codingPath + [key])
    }

    private func decoder(_ key: some CodingKey) throws -> ItemDecoder {
        ItemDecoder(item: try item(key), codingPath: codingPath + [key])
    }
}

struct UnkeyedItemDecoder: UnkeyedDecodingContainer {
    let items: [CBOR]
    let codingPath: [any CodingKey]
    var currentIndex = 0

    init(items: [CBOR], codingPath: [any CodingKey]) {
        self.items = items
        self.codingPath = codingPath
    }

    var count: Int? { items.count }
    var isAtEnd: Bool { currentIndex >= items.count }

    mutating func decodeNil() throws -> Bool {
        guard try peek() == .null else { return false }
        currentIndex += 1
        return true
    }

    mutating func decode(_ type: Bool.Type) throws -> Bool { try next(type) }
    mutating func decode(_ type: String.Type) throws -> String { try next(type) }
    mutating func decode(_ type: Double.Type) throws -> Double { try next(type) }
    mutating func decode(_ type: Float.Type) throws -> Float { try next(type) }
    mutating func decode(_ type: Int.Type) throws -> Int { try next(type) }
    mutating func decode(_ type: Int8.Type) throws -> Int8 { try next(type) }
    mutating func decode(_ type: Int16.Type) throws -> Int16 { try next(type) }
    mutating func decode(_ type: Int32.Type) throws -> Int32 { try next(type) }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { try next(type) }
    mutating func decode(_ type: UInt.Type) throws -> UInt { try next(type) }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try next(type) }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try next(type) }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try next(type) }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try next(type) }
    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T { try next(type) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
        try nextDecoder().container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
        try nextDecoder().unkeyedContainer()
    }

    mutating func superDecoder() throws -> any Decoder { try nextDecoder() }

    private func peek() throws -> CBOR {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(CBOR.self, .init(codingPath: codingPath, debugDescription: "past the end"))
        }
        return items[currentIndex]
    }

    private mutating func next<T: Decodable>(_ type: T.Type) throws -> T {
        let value = try ItemDecoder.value(type, from: peek(), at: codingPath + [ItemKey(index: currentIndex)])
        currentIndex += 1
        return value
    }

    private mutating func nextDecoder() throws -> ItemDecoder {
        let decoder = ItemDecoder(item: try peek(), codingPath: codingPath + [ItemKey(index: currentIndex)])
        currentIndex += 1
        return decoder
    }
}

struct SingleItemDecoder: SingleValueDecodingContainer {
    let item: CBOR
    let codingPath: [any CodingKey]

    func decodeNil() -> Bool { item == .null }
    func decode(_ type: Bool.Type) throws -> Bool { try value(type) }
    func decode(_ type: String.Type) throws -> String { try value(type) }
    func decode(_ type: Double.Type) throws -> Double { try value(type) }
    func decode(_ type: Float.Type) throws -> Float { try value(type) }
    func decode(_ type: Int.Type) throws -> Int { try value(type) }
    func decode(_ type: Int8.Type) throws -> Int8 { try value(type) }
    func decode(_ type: Int16.Type) throws -> Int16 { try value(type) }
    func decode(_ type: Int32.Type) throws -> Int32 { try value(type) }
    func decode(_ type: Int64.Type) throws -> Int64 { try value(type) }
    func decode(_ type: UInt.Type) throws -> UInt { try value(type) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try value(type) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try value(type) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try value(type) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try value(type) }
    func decode<T: Decodable>(_ type: T.Type) throws -> T { try value(type) }

    private func value<T: Decodable>(_ type: T.Type) throws -> T {
        try ItemDecoder.value(type, from: item, at: codingPath)
    }
}
