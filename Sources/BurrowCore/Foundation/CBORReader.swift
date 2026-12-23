import Foundation
import SwiftCBOR

/// Reads the subset of CBOR that Wire writes, and nothing else.
///
/// SwiftCBOR's general decoder builds maps as `[CBOR: CBOR]` before we can
/// look at the keys, and `CBOR`'s hashing is not consistent with its equality
/// for every item (a map's hash follows its dictionary's iteration order), so a
/// hostile map whose keys are equal maps can trap inside the dictionary insert.
/// Wire only ever writes text-string map keys, so this reader refuses every
/// other key before anything is inserted. It also refuses tags, indefinite
/// lengths, undefined and other simple values, checks every length against the
/// bytes that are left, limits nesting to `Wire.maximumDepth` and the number of
/// items to what the caller allows, and refuses integers a signed 64-bit one can't hold.
///
/// It does not check that the encoding is canonical; `Wire.decode` does that by
/// encoding the result again and comparing the bytes.
struct CBORReader {
    enum Failure: Error {
        case malformed
    }

    private let bytes: [UInt8]
    private var offset = 0
    private var items: Int

    private init(_ data: Data, items: Int) {
        bytes = [UInt8](data)
        self.items = items
    }

    /// The single item that makes up all of `data`.
    static func item(from data: Data, items: Int) throws(Failure) -> CBOR {
        var reader = CBORReader(data, items: items)
        let item = try reader.item(depth: 0)
        guard reader.offset == reader.bytes.count else { throw .malformed }
        return item
    }

    private var remaining: Int { bytes.count - offset }

    private mutating func byte() throws(Failure) -> UInt8 {
        guard offset < bytes.count else { throw .malformed }
        defer { offset += 1 }
        return bytes[offset]
    }

    private mutating func take(_ count: Int) throws(Failure) -> ArraySlice<UInt8> {
        guard count <= remaining else { throw .malformed }
        defer { offset += count }
        return bytes[offset..<offset + count]
    }

    private mutating func number(_ size: Int) throws(Failure) -> UInt64 {
        try take(size).reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// The argument that follows an initial byte with major type 0 to 5.
    private mutating func argument(_ info: UInt8) throws(Failure) -> UInt64 {
        switch info {
        case 0..<24: UInt64(info)
        case 24: try number(1)
        case 25: try number(2)
        case 26: try number(4)
        case 27: try number(8)
        default: throw .malformed  // reserved, or an indefinite length
        }
    }

    private mutating func integer(_ info: UInt8) throws(Failure) -> UInt64 {
        let value = try argument(info)
        guard value <= UInt64(Int64.max) else { throw .malformed }
        return value
    }

    /// A length that must fit in what is left, given each element takes at least `minimum` bytes.
    private mutating func length(_ info: UInt8, minimum: Int = 1) throws(Failure) -> Int {
        let length = try argument(info)
        guard length <= UInt64(remaining / minimum) else { throw .malformed }
        return Int(length)
    }

    private mutating func item(depth: Int) throws(Failure) -> CBOR {
        items -= 1
        guard depth <= Wire.maximumDepth, items >= 0 else { throw .malformed }
        let initial = try byte()
        let info = initial & 0x1f
        switch initial >> 5 {
        case 0:
            return .unsignedInt(try integer(info))
        case 1:
            return .negativeInt(try integer(info))
        case 2:
            return .byteString(Array(try take(try length(info))))
        case 3:
            return .utf8String(try text(info))
        case 4:
            let count = try length(info)
            var items: [CBOR] = []
            for _ in 0..<count {
                items.append(try item(depth: depth + 1))
            }
            return .array(items)
        case 5:
            let count = try length(info, minimum: 2)
            var map: [CBOR: CBOR] = [:]
            for _ in 0..<count {
                // Text strings hash consistently with their equality, so this
                // lookup is sound; any other key type is refused before insertion.
                let keyInitial = try byte()
                guard keyInitial >> 5 == 3 else { throw .malformed }
                let key = CBOR.utf8String(try text(keyInitial & 0x1f))
                guard map[key] == nil else { throw .malformed }
                map[key] = try item(depth: depth + 1)
            }
            return .map(map)
        case 7:
            return try simple(info)
        default:
            throw .malformed  // tags
        }
    }

    private mutating func text(_ info: UInt8) throws(Failure) -> String {
        let utf8 = try take(try length(info))
        guard let text = String(validating: utf8, as: UTF8.self) else { throw .malformed }
        return text
    }

    private mutating func simple(_ info: UInt8) throws(Failure) -> CBOR {
        switch info {
        case 20: return .boolean(false)
        case 21: return .boolean(true)
        case 22: return .null
        case 25: return .double(Self.double(half: UInt16(try number(2))))
        case 26: return .double(Self.double(float: UInt32(try number(4))))
        case 27: return .double(Double(bitPattern: try number(8)))
        default: throw .malformed  // undefined, other simple values, break
        }
    }

    /// Widens half-precision bits exactly, keeping a NaN's sign and payload.
    static func double(half bits: UInt16) -> Double {
        let sign = UInt64(bits & 0x8000) << 48
        let exponent = Int(bits >> 10 & 0x1f)
        let significand = UInt64(bits & 0x03ff)
        switch exponent {
        case 0x1f:
            return Double(bitPattern: sign | 0x7ff0_0000_0000_0000 | significand << 42)
        case 0:
            return Double(sign: sign == 0 ? .plus : .minus, exponent: -24, significand: Double(significand))
        default:
            return Double(sign: sign == 0 ? .plus : .minus, exponent: exponent - 25, significand: Double(significand | 0x400))
        }
    }

    /// Widens single-precision bits exactly, keeping a NaN's sign and payload.
    static func double(float bits: UInt32) -> Double {
        let float = Float(bitPattern: bits)
        guard float.isNaN else { return Double(float) }
        let sign = UInt64(bits & 0x8000_0000) << 32
        return Double(bitPattern: sign | 0x7ff0_0000_0000_0000 | UInt64(bits & 0x007f_ffff) << 29)
    }
}
