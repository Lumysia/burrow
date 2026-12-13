import Foundation
import Synchronization
import Testing
@testable import BurrowCore

struct FoundationTests {
    @Test(arguments: [
        (UInt8(0x00), "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon art"),
        (UInt8(0x7f), "legal winner thank year wave sausage worth useful legal winner thank year wave sausage worth useful legal winner thank year wave sausage worth title"),
        (UInt8(0xff), "zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo vote"),
    ])
    func recoveryPhrasesAreBIP39(byte: UInt8, words: String) throws {
        let root = Data(repeating: byte, count: 32)
        #expect(RecoveryPhrase(root: root).text == words)
        let typed = try #require(RecoveryPhrase("  " + words.uppercased().replacingOccurrences(of: " ", with: "\n ")))
        #expect(typed.root == root)
    }

    @Test func aPhraseWithABadChecksumIsRejected() {
        #expect(RecoveryPhrase(Array(repeating: "zoo", count: 24).joined(separator: " ")) == nil)
        #expect(RecoveryPhrase(Array(repeating: "abandon", count: 23).joined(separator: " ")) == nil)
        #expect(RecoveryPhrase("abandon notaword " + Array(repeating: "abandon", count: 22).joined(separator: " ")) == nil)
    }

    @Test func identifiersRoundTripThroughText() throws {
        let person = PersonID.random()
        #expect(person.description.count == 52)
        #expect(PersonID(person.description) == person)
        #expect(PersonID(person.description.uppercased()) == person)
        #expect(PersonID(String(person.description.dropLast())) == nil)
        #expect(try Wire.decode(PersonID.self, from: try Wire.encode(person), limit: 64) == person)
    }

    @Test func friendCodesAreEightyBitsOfThePersonAndASalt() throws {
        let person = try PersonID(bytes: Data((0..<32).map { UInt8($0) }))
        let salt = Data(repeating: 7, count: FriendCode.saltBytes)
        let code = FriendCode(person: person, salt: salt)
        #expect(code.description == "6Z3X-D4SP-VKPX-CP9B")
        #expect(FriendCode(code.description.lowercased().replacingOccurrences(of: "-", with: " ")) == code)
        #expect(FriendCode(String(code.description.dropLast())) == nil)
        #expect(code.matches(person, salt: salt))
        #expect(!code.matches(person, salt: Data(repeating: 8, count: FriendCode.saltBytes)))
        #expect(!code.matches(.random(), salt: salt))
        #expect(person.shortCode == "000G-40R4")
    }

    @Test func wireRejectsTrailingBytesAndOversizedInput() throws {
        let encoded = try Wire.encode(MessageID(scope: .own, author: .random(), sequence: 7))
        #expect(throws: WireError.malformed) { try Wire.decode(MessageID.self, from: encoded + Data([0]), limit: 1024) }
        #expect(throws: WireError.tooLarge(limit: 8)) { try Wire.decode(MessageID.self, from: encoded, limit: 8) }
        #expect(throws: WireError.malformed) { try Wire.decode(MessageID.self, from: Data([0xff, 0x00]), limit: 1024) }
    }

    @Test func theClockNeverRunsBackwardsAndRefusesFarFutures() throws {
        let wall = Mutex<UInt64>(1_000)
        let device = DeviceID.random()
        let clock = HybridClock(device: device) { wall.withLock { $0 } }
        let first = clock.now()
        wall.withLock { $0 = 500 }
        let second = clock.now()
        #expect(first < second)
        try clock.witness(HybridTime(milliseconds: 5_000, counter: 3, device: .random()))
        #expect(clock.now() > HybridTime(milliseconds: 5_000, counter: 3, device: device))
        #expect(throws: ClockError.tooFarAhead) {
            try clock.witness(HybridTime(milliseconds: 500 + HybridClock.maximumLead + 1, counter: 0, device: .random()))
        }
    }
}

