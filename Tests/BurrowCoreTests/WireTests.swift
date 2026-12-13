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
