import Foundation
import SwiftCBOR
import Testing
@testable import BurrowCore

struct WireTests {
    struct Narrow: Codable, Equatable {
        let small: Int8
        let flag: Bool
    }

    struct Tags: Codable, Hashable {
        let names: Set<String>
        let owners: [PersonID: Int]
        let note: String?
    }

    let signature = SigningKey.generate().sign(Data("x".utf8), for: Purpose("test"))

    func bytes(_ item: CBOR) -> Data { Data(item.encode(options: Wire.options)) }

    @Test(.timeLimit(.minutes(1))) func longArraysAndMapsEncodeInLinearTime() throws {
        let count = 200_000
        let array = try Wire.decode([UInt32].self, from: try Wire.encode(Array(0..<UInt32(count))), limit: .max)
        #expect(array.count == count)
        let map = try Wire.decode([String: UInt32].self, from: try Wire.encode(Dictionary(uniqueKeysWithValues: (0..<UInt32(20_000)).map { ("k\($0)", $0) })), limit: .max)
        #expect(map.count == 20_000)
    }

    func signatureItem(suite: CBOR) -> CBOR {
        .map([.utf8String("suite"): suite, .utf8String("mlDSA"): .byteString([UInt8](signature.mlDSA)), .utf8String("ed25519"): .byteString([UInt8](signature.ed25519))])
    }

    @Test func outOfRangeIntegersAreRejectedNotTrapped() throws {
        #expect(throws: WireError.malformed) { try Wire.decode(Signature.self, from: bytes(signatureItem(suite: .unsignedInt(70_000))), limit: 8192) }
        #expect(throws: WireError.malformed) { try Wire.decode(Signature.self, from: bytes(signatureItem(suite: .negativeInt(0))), limit: 8192) }
        let time = CBOR.map([.utf8String("milliseconds"): .unsignedInt(1), .utf8String("counter"): .unsignedInt(UInt64(UInt32.max) + 1), .utf8String("device"): .byteString([UInt8](DeviceID.random().bytes))])
        #expect(throws: WireError.malformed) { try Wire.decode(HybridTime.self, from: bytes(time), limit: 1024) }
        let narrow = CBOR.map([.utf8String("small"): .negativeInt(UInt64.max), .utf8String("flag"): .boolean(true)])
        #expect(throws: WireError.malformed) { try Wire.decode(Narrow.self, from: bytes(narrow), limit: 1024) }
        let fits = Narrow(small: -128, flag: false)
        #expect(try Wire.decode(Narrow.self, from: Wire.encode(fits), limit: 1024) == fits)
        #expect(try Wire.decode(Signature.self, from: bytes(signatureItem(suite: .unsignedInt(1))), limit: 8192) == signature)
    }

    @Test func deepNestingIsRejectedBeforeItExhaustsTheStack() {
        let deep = Data(repeating: 0x81, count: 4_000) + Data([0x00])
        #expect(throws: WireError.malformed) { try Wire.decode([Int].self, from: deep, limit: 1 << 20) }
        let justOver = Data(repeating: 0x81, count: Wire.maximumDepth + 1) + Data([0x00])
        #expect(throws: WireError.malformed) { try Wire.decode([Int].self, from: justOver, limit: 1 << 20) }
        indirect enum Chain: Codable { case end, link(Chain) }
        let chain = (0..<Wire.maximumDepth).reduce(Chain.end) { chain, _ in .link(chain) }
        #expect(throws: WireError.unencodable) { try Wire.encode(chain) }
    }

    @Test func aFrameHoldsALimitedNumberOfItems() throws {
        let many = [UInt32](repeating: 0, count: Wire.maximumItems - 1)
        #expect(try Wire.decode([UInt32].self, from: Wire.encode(many), limit: .max).count == many.count)
        #expect(throws: WireError.malformed) { try Wire.decode([UInt32].self, from: Wire.encode(many + [0]), limit: .max) }
    }

    @Test func onlyTheCanonicalEncodingIsAccepted() throws {
        let canonical = try Wire.encode(signature)
        #expect(try Wire.decode(Signature.self, from: canonical, limit: 8192) == signature)
        let duplicateKey = Data([0xa2, 0x61, 0x61, 0x01, 0x61, 0x61, 0x02])
        #expect(throws: WireError.malformed) { try Wire.decode([String: Int].self, from: duplicateKey, limit: 64) }
        let indefinite = Data([0x9f, 0x01, 0x02, 0xff])
        #expect(throws: WireError.malformed) { try Wire.decode([Int].self, from: indefinite, limit: 64) }
        let longInteger = Data([0x18, 0x05])
        #expect(throws: WireError.malformed) { try Wire.decode(Int.self, from: longInteger, limit: 64) }
        let unsortedKeys = Data([0xa2, 0x61, 0x62, 0x01, 0x61, 0x61, 0x02])
        #expect(throws: WireError.malformed) { try Wire.decode([String: Int].self, from: unsortedKeys, limit: 64) }
        #expect(throws: WireError.malformed) { try Wire.decode(Int.self, from: Data([0x05, 0x00]), limit: 64) }
    }

    @Test func setsAndDictionariesEncodeTheSameWayEveryTime() throws {
        let owners = (0..<20).map { _ in PersonID.random() }
        let tags = Tags(names: Set((0..<20).map { "tag \($0)" }), owners: Dictionary(uniqueKeysWithValues: owners.enumerated().map { ($1, $0) }), note: nil)
        let first = try Wire.encode(tags)
        for _ in 0..<10 {
            let rebuilt = Tags(names: Set(tags.names.shuffled()), owners: Dictionary(uniqueKeysWithValues: tags.owners.shuffled()), note: nil)
            #expect(try Wire.encode(rebuilt) == first)
        }
        #expect(try Wire.decode(Tags.self, from: first, limit: 1 << 16) == tags)
    }

    /// Found by the fuzzer: map keys that are equal maps written in different
    /// orders hash differently in SwiftCBOR, which trapped inside its dictionary
    /// insert ("Duplicate keys of type CBOR were found in a Dictionary"). The
    /// trap depends on hash seeds, so the vector is decoded many times.
    @Test func mapsAsMapKeysAreRejectedNotTrapped() {
        func text(_ string: String) -> [UInt8] { [0x60 + UInt8(string.utf8.count)] + Array(string.utf8) }
        let letters = (0..<8).map { String(UnicodeScalar(UInt8(97 + $0))) }
        var generator = SystemRandomNumberGenerator()
        var entries: [[UInt8]] = (0..<6).map { _ in
            [0xa8] + letters.shuffled(using: &generator).flatMap { text($0) + [0x01] } + [0x00]
        }
        entries += (0..<40).map { $0 < 24 ? [UInt8($0), 0x00] : [0x18, UInt8($0), 0x00] }
        for _ in 0..<200 {
            let vector = Data([0xb8, UInt8(entries.count)] + entries.shuffled(using: &generator).joined())
            #expect(throws: WireError.malformed) { try Wire.decode([String: Int].self, from: vector, limit: 1 << 16) }
        }
        let nanKeys = Data([0xa2, 0xf9, 0x7e, 0x00, 0x01, 0xf9, 0x7e, 0x00, 0x02])
        #expect(throws: WireError.malformed) { try Wire.decode([String: Int].self, from: nanKeys, limit: 64) }
    }

    @Test func onlyWiresSubsetOfCBORIsRead() {
        let cases: [(String, [UInt8])] = [
            ("tag", [0xc1, 0x00]),
            // Found by the fuzzer: SwiftCBOR read this as a date and trapped converting it back to Int64.
            ("date tag with a huge integer", [0xc1, 0x1b, 0xfe, 0x29, 0x52, 0x61, 0x65, 0x52, 0x65, 0x70]),
            ("undefined", [0xf7]),
            ("simple value", [0xf8, 0x20]),
            ("break", [0xff]),
            ("reserved argument", [0x1c]),
            ("indefinite text", [0x7f, 0x61, 0x61, 0xff]),
            ("integer map key", [0xa1, 0x01, 0x01]),
            ("text longer than the input", [0x7b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]),
            ("array longer than the input", [0x9b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]),
            ("map longer than the input", [0xba, 0x00, 0x00, 0x00, 0x02, 0x61, 0x61]),
            ("invalid UTF-8", [0x62, 0xc3, 0x28]),
            ("truncated", [0x19, 0x01]),
        ]
        for (name, bytes) in cases {
            #expect(throws: WireError.malformed, "\(name)") { try Wire.decode(CBORProbe.self, from: Data(bytes), limit: 64) }
        }
    }

    @Test func floatsRoundTripExactly() throws {
        let doubles: [Double] = [0, -0.0, 1, -2.5, 65504, 1e-7, .leastNonzeroMagnitude, .greatestFiniteMagnitude, .infinity, -.infinity, 0.1, Double(Float.leastNonzeroMagnitude), 5.960464477539063e-8]
        for value in doubles {
            #expect(try Wire.decode(Double.self, from: Wire.encode(value), limit: 64).bitPattern == value.bitPattern)
        }
        let floats: [Float] = [0, -0.0, 1.5, 0.1, .leastNonzeroMagnitude, .greatestFiniteMagnitude, -.infinity]
        for value in floats {
            #expect(try Wire.decode(Float.self, from: Wire.encode(value), limit: 64).bitPattern == value.bitPattern)
        }
        #expect(try Wire.decode(Double.self, from: Wire.encode(Double.nan), limit: 64).isNaN)
        let payload = Double(bitPattern: 0x7ff8_0000_2000_0000)
        #expect(try Wire.decode(Double.self, from: Wire.encode(payload), limit: 64).bitPattern == payload.bitPattern)
        #expect(CBORReader.double(half: 0x3c00) == 1)
        #expect(CBORReader.double(half: 0x0001) == 5.960464477539063e-8)
        #expect(CBORReader.double(half: 0x7bff) == 65504)
        #expect(CBORReader.double(half: 0xfc00) == -.infinity)
        #expect(CBORReader.double(half: 0x8000).bitPattern == (-0.0 as Double).bitPattern)
        #expect(CBORReader.double(half: 0xc580) == -5.5)
        #expect(CBORReader.double(half: 0x7e01).bitPattern == 0x7ff8_0400_0000_0000)
        #expect(throws: WireError.malformed) { try Wire.decode(Double.self, from: Data([0xfa, 0x3f, 0x80, 0x00, 0x00]), limit: 64) }
    }

    @Test func aMaximalCounterFromAPeerDoesNotOverflowTheClock() throws {
        let device = DeviceID.random()
        let clock = HybridClock(device: device) { 1_000 }
        let remote = HybridTime(milliseconds: 1_000, counter: .max, device: .random())
        try clock.witness(remote)
        let next = clock.now()
        #expect(next > remote)
        #expect(clock.now() > next)
    }
}

/// Accepts any single value, so a rejection comes from the reader, not the type.
private struct CBORProbe: Decodable {
    init(from decoder: any Decoder) throws {
        _ = try decoder.singleValueContainer()
    }
}
