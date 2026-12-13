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

    @Test func wideNegativeIntegersRoundTrip() throws {
        for value in [Int128(Int64.min), Int128(Int64.min) - 1, -(Int128(1) << 64)] {
            #expect(try Wire.decode(Int128.self, from: Wire.encode(value), limit: 64) == value)
        }
        #expect(throws: WireError.unencodable) { try Wire.encode(-(Int128(1) << 64) - 1) }
        #expect(throws: WireError.malformed) { try Wire.decode(UInt8.self, from: Wire.encode(-1), limit: 64) }
    }

    @Test func identityBytesIgnoreUnicodeFormAndTheSignOfZero() throws {
        #expect(try Wire.identity("caf\u{e9}") == Wire.identity("cafe\u{301}"))
        #expect(try Wire.identity(["caf\u{e9}": [0.0]]) == Wire.identity(["cafe\u{301}": [-0.0]]))
        #expect(try Wire.encode("cafe\u{301}") != Wire.encode("caf\u{e9}"))
    }
}
