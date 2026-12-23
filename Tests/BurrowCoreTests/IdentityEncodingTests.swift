import Foundation
import Testing
@testable import BurrowCore

struct IdentityEncodingTests {
    @Test func everyKeyTypeButStringEncodesAsSortedPairs() throws {
        let byInt: [Int: String] = [2: "b", 1: "a"]
        let byByte: [UInt8: String] = [2: "b", 1: "a"]
        let pairs = Data([0x84, 0x01, 0x61, 0x61, 0x02, 0x61, 0x62])
        #expect(try Wire.encode(byInt) == pairs)
        #expect(try Wire.encode(byByte) == pairs)
        #expect(try Wire.decode([Int: String].self, from: pairs, limit: 64) == byInt)
        #expect(try Wire.decode([UInt8: String].self, from: pairs, limit: 64) == byByte)
        #expect(try Wire.encode(["b": 2, "a": 1]) == Data([0xa2, 0x61, 0x61, 0x01, 0x61, 0x62, 0x02]))
    }

    @Test func integersFitSixtyFourSignedBits() throws {
        for value in [Int64.min, -1, 0, .max] {
            #expect(try Wire.decode(Int64.self, from: Wire.encode(value), limit: 64) == value)
        }
        #expect(try Wire.decode(UInt64.self, from: Wire.encode(UInt64(Int64.max)), limit: 64) == UInt64(Int64.max))
        #expect(throws: WireError.unencodable) { try Wire.encode(UInt64(Int64.max) + 1) }
        for wider in [Data([0x1b, 0x80]) + Data(count: 7), Data([0x1b]) + Data(repeating: 0xff, count: 8), Data([0x3b, 0x80]) + Data(count: 7)] {
            #expect(throws: WireError.malformed) { try Wire.decode(UInt64.self, from: wider, limit: 64) }
            #expect(throws: WireError.malformed) { try Wire.decode(Int128.self, from: wider, limit: 64) }
        }
        #expect(throws: WireError.malformed) { try Wire.decode(UInt8.self, from: Wire.encode(-1), limit: 64) }
    }

    @Test func identityBytesIgnoreUnicodeFormAndTheSignOfZero() throws {
        #expect(try Wire.identity("caf\u{e9}") == Wire.identity("cafe\u{301}"))
        #expect(try Wire.identity(["caf\u{e9}": [0.0]]) == Wire.identity(["cafe\u{301}": [-0.0]]))
        #expect(try Wire.encode("cafe\u{301}") != Wire.encode("caf\u{e9}"))
    }
}
