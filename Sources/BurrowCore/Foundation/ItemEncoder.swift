import Foundation
import SwiftCBOR

final class Slot {
    enum Content {
        case empty
        case item(CBOR)
        case map([String: Slot])
        case array([Slot])
    }

    var content: Content = .empty

    func item() -> CBOR {
        switch content {
        case .empty: .map([:])
        case .item(let item): item
        case .map(let entries): .map(Dictionary(uniqueKeysWithValues: entries.map { (CBOR.utf8String($0), $1.item()) }))
        case .array(let slots): .array(slots.map { $0.item() })
        }
    }

    func child(_ key: String) -> Slot {
        guard case .map(var entries) = content else {
            let slot = Slot()
            content = .map([key: slot])
            return slot
        }
        content = .empty
        let slot = Slot()
        entries[key] = slot
        content = .map(entries)
        return slot
    }

    func appended() -> Slot {
        let slot = Slot()
        guard case .array(var slots) = content else {
            content = .array([slot])
            return slot
        }
        content = .empty
        slots.append(slot)
        content = .array(slots)
        return slot
    }
}

protocol CanonicalUnordered {
    func canonicalItems(_ encode: (any Encodable) throws -> CBOR) throws -> [CBOR]?
}

extension Set: CanonicalUnordered where Element: Encodable {
    func canonicalItems(_ encode: (any Encodable) throws -> CBOR) throws -> [CBOR]? {
        try map { try encode($0) }.sorted(by: CBOR.canonicalOrder)
    }
}

extension Dictionary: CanonicalUnordered where Key: Encodable, Value: Encodable {
    func canonicalItems(_ encode: (any Encodable) throws -> CBOR) throws -> [CBOR]? {
        if Key.self == String.self { return nil }
        return try map { (try encode($0.key), try encode($0.value)) }
            .sorted { CBOR.canonicalOrder($0.0, $1.0) }
            .flatMap { [$0.0, $0.1] }
    }
}

extension CBOR {
    static func canonicalOrder(_ lhs: CBOR, _ rhs: CBOR) -> Bool {
        lhs.encode(options: Wire.options).lexicographicallyPrecedes(rhs.encode(options: Wire.options))
    }
}

struct ItemEncoder: Encoder {
    let slot: Slot
    let codingPath: [any CodingKey]
    let forIdentity: Bool
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    static func item(for value: some Encodable, forIdentity: Bool = false) throws -> CBOR {
        let slot = Slot()
        try ItemEncoder(slot: slot, codingPath: [], forIdentity: forIdentity).put(value, into: slot, at: [])
        return slot.item()
    }

    func name(_ key: some CodingKey) -> String {
        forIdentity ? key.stringValue.precomposedStringWithCanonicalMapping : key.stringValue
    }

    func nested(_ slot: Slot, at path: [any CodingKey]) -> ItemEncoder {
        ItemEncoder(slot: slot, codingPath: path, forIdentity: forIdentity)
    }

    func put(_ value: some Encodable, into slot: Slot, at path: [any CodingKey]) throws {
        guard path.count < Wire.maximumDepth else {
            throw EncodingError.invalidValue(value, .init(codingPath: path, debugDescription: "nested too deeply"))
        }
        if let item = try Self.primitive(value, at: path, forIdentity: forIdentity) {
            slot.content = .item(item)
        } else if let unordered = value as? any CanonicalUnordered,
                  let items = try unordered.canonicalItems({ element in
                      let child = Slot()
                      try put(element, into: child, at: path)
                      return child.item()
                  }) {
            slot.content = .item(.array(items))
        } else {
            try value.encode(to: nested(slot, at: path))
        }
    }

    static func primitive(_ value: Any, at path: [any CodingKey], forIdentity: Bool) throws -> CBOR? {
        switch value {
        case let data as Data: return .byteString([UInt8](data))
        case let bool as Bool: return .boolean(bool)
        case let string as String: return .utf8String(forIdentity ? string.precomposedStringWithCanonicalMapping : string)
        case let double as Double: return .double(forIdentity ? identity(double) : double)
        case let float as Float: return .float(forIdentity ? identity(float) : float)
        case let integer as any FixedWidthInteger: return try Self.integer(integer, at: path)
        default: return nil
        }
    }

    static func identity<F: BinaryFloatingPoint>(_ value: F) -> F {
        value.isNaN ? .nan : value == 0 ? 0 : value
    }

    static func integer<I: FixedWidthInteger>(_ value: I, at path: [any CodingKey]) throws -> CBOR {
        if value >= 0, let unsigned = UInt64(exactly: value) { return .unsignedInt(unsigned) }
        if value < 0, let magnitude = UInt64(exactly: (value + 1).magnitude) { return .negativeInt(magnitude) }
        throw EncodingError.invalidValue(value, .init(codingPath: path, debugDescription: "integer out of CBOR range"))
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        if case .map = slot.content {} else { slot.content = .map([:]) }
        return KeyedEncodingContainer(KeyedItemEncoder(encoder: self))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        if case .array = slot.content {} else { slot.content = .array([]) }
        return UnkeyedItemEncoder(encoder: self)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        SingleItemEncoder(encoder: self)
    }
}

struct KeyedItemEncoder<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let encoder: ItemEncoder
    var codingPath: [any CodingKey] { encoder.codingPath }

    mutating func encodeNil(forKey key: Key) throws { encoder.slot.child(encoder.name(key)).content = .item(.null) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: String, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { try put(value, key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { try put(value, key) }
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { try put(value, key) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        nested(key).container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        nested(key).unkeyedContainer()
    }

    mutating func superEncoder() -> any Encoder { nested(ItemKey("super")) }

    mutating func superEncoder(forKey key: Key) -> any Encoder { nested(key) }

    private func put(_ value: some Encodable, _ key: some CodingKey) throws {
        try encoder.put(value, into: encoder.slot.child(encoder.name(key)), at: codingPath + [key])
    }

    private func nested(_ key: some CodingKey) -> ItemEncoder {
        encoder.nested(encoder.slot.child(encoder.name(key)), at: codingPath + [key])
    }
}

struct UnkeyedItemEncoder: UnkeyedEncodingContainer {
    let encoder: ItemEncoder
    var codingPath: [any CodingKey] { encoder.codingPath }
    var count: Int {
        if case .array(let slots) = encoder.slot.content { slots.count } else { 0 }
    }

    mutating func encodeNil() throws { encoder.slot.appended().content = .item(.null) }
    mutating func encode(_ value: Bool) throws { try put(value) }
    mutating func encode(_ value: String) throws { try put(value) }
    mutating func encode(_ value: Double) throws { try put(value) }
    mutating func encode(_ value: Float) throws { try put(value) }
    mutating func encode(_ value: Int) throws { try put(value) }
    mutating func encode(_ value: Int8) throws { try put(value) }
    mutating func encode(_ value: Int16) throws { try put(value) }
    mutating func encode(_ value: Int32) throws { try put(value) }
    mutating func encode(_ value: Int64) throws { try put(value) }
    mutating func encode(_ value: UInt) throws { try put(value) }
    mutating func encode(_ value: UInt8) throws { try put(value) }
    mutating func encode(_ value: UInt16) throws { try put(value) }
    mutating func encode(_ value: UInt32) throws { try put(value) }
    mutating func encode(_ value: UInt64) throws { try put(value) }
    mutating func encode<T: Encodable>(_ value: T) throws { try put(value) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        nested().container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { nested().unkeyedContainer() }

    mutating func superEncoder() -> any Encoder { nested() }

    private func put(_ value: some Encodable) throws {
        try encoder.put(value, into: encoder.slot.appended(), at: codingPath + [ItemKey(index: count)])
    }

    private func nested() -> ItemEncoder {
        let path = codingPath + [ItemKey(index: count)]
        return encoder.nested(encoder.slot.appended(), at: path)
    }
}

struct SingleItemEncoder: SingleValueEncodingContainer {
    let encoder: ItemEncoder
    var codingPath: [any CodingKey] { encoder.codingPath }

    mutating func encodeNil() throws { encoder.slot.content = .item(.null) }
    mutating func encode(_ value: Bool) throws { try put(value) }
    mutating func encode(_ value: String) throws { try put(value) }
    mutating func encode(_ value: Double) throws { try put(value) }
    mutating func encode(_ value: Float) throws { try put(value) }
    mutating func encode(_ value: Int) throws { try put(value) }
    mutating func encode(_ value: Int8) throws { try put(value) }
    mutating func encode(_ value: Int16) throws { try put(value) }
    mutating func encode(_ value: Int32) throws { try put(value) }
    mutating func encode(_ value: Int64) throws { try put(value) }
    mutating func encode(_ value: UInt) throws { try put(value) }
    mutating func encode(_ value: UInt8) throws { try put(value) }
    mutating func encode(_ value: UInt16) throws { try put(value) }
    mutating func encode(_ value: UInt32) throws { try put(value) }
    mutating func encode(_ value: UInt64) throws { try put(value) }
    mutating func encode<T: Encodable>(_ value: T) throws { try put(value) }

    private func put(_ value: some Encodable) throws {
        try encoder.put(value, into: encoder.slot, at: codingPath)
    }
}

struct ItemKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(_ string: String) {
        stringValue = string
        intValue = nil
    }

    init(index: Int) {
        stringValue = String(index)
        intValue = index
    }

    init?(stringValue: String) { self.init(stringValue) }

    init?(intValue: Int) { self.init(index: intValue) }
}
