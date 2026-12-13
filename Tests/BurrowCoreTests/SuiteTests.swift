import Crypto
import Foundation
import Testing
@testable import BurrowCore

struct SuiteTests {
    @Test func xWingMatchesItsVectors() throws {
        for vector in try Vectors.list("x-wing") {
            let key = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: vector.hex("sk"), publicKey: nil)
            #expect(key.publicKey.rawRepresentation == vector.hex("pk"))
            let shared = try key.decapsulate(vector.hex("ct"))
            #expect(shared.withUnsafeBytes { Data($0) } == vector.hex("ss"))
        }
    }

    @Test func mlDSAKeysMatchTheirSeeds() throws {
        let example = try Vectors.object("ml-dsa-65")
        let wycheproof = try Vectors.object("ml-dsa-65-wycheproof")
        let pairs = [(example.hex("seed"), example.hex("public"))]
            + wycheproof.list("keys").map { ($0.hex("seed"), $0.hex("publicKey")) }
        for (seed, expected) in pairs {
            let key = try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil)
            #expect(key.publicKey.rawRepresentation == expected)
        }
    }

    @Test func mlDSAVerifiesAsWycheproofSays() throws {
        for group in try Vectors.object("ml-dsa-65-wycheproof").list("verify") {
            let key = try? MLDSA65.PublicKey(rawRepresentation: group.hex("publicKey"))
            for test in group.list("tests") {
                let verified = key?.isValidSignature(test.hex("sig"), for: test.hex("msg")) ?? false
                #expect(verified == (test.string("result") == "valid"), "test \(test.string("tcId"))")
            }
        }
    }

    @Test func hybridSignaturesNeedBothHalves() throws {
        let key = SigningKey.generate()
        let message = Data("a device list".utf8)
        let signature = key.sign(message, for: Purpose("test"))
        let verifying = key.verifyingKey
        #expect(verifying.isValidSignature(signature, for: message, purpose: Purpose("test")))
        #expect(!verifying.isValidSignature(signature, for: message, purpose: Purpose("other")))
        #expect(!verifying.isValidSignature(signature, for: Data("another".utf8), purpose: Purpose("test")))
        let other = SigningKey.generate().sign(message, for: Purpose("test"))
        #expect(!verifying.isValidSignature(Signature(suite: .one, mlDSA: signature.mlDSA, ed25519: other.ed25519), for: message, purpose: Purpose("test")))
        #expect(!verifying.isValidSignature(Signature(suite: .one, mlDSA: other.mlDSA, ed25519: signature.ed25519), for: message, purpose: Purpose("test")))
    }

    @Test func sealedDataOpensOnlyWithItsPurposeAndAdditionalData() throws {
        let key = OpeningKey.generate()
        let sealed = try key.sealingKey.seal(Data("a sender key".utf8), for: Purpose("test"), authenticating: Data("announcement".utf8))
        #expect(try key.open(sealed, for: Purpose("test"), authenticating: Data("announcement".utf8)) == Data("a sender key".utf8))
        #expect(throws: CryptoFailure.cannotOpen) { try key.open(sealed, for: Purpose("other"), authenticating: Data("announcement".utf8)) }
        #expect(throws: CryptoFailure.cannotOpen) { try key.open(sealed, for: Purpose("test"), authenticating: Data("another".utf8)) }
        #expect(throws: CryptoFailure.cannotOpen) { try OpeningKey.generate().open(sealed, for: Purpose("test"), authenticating: Data("announcement".utf8)) }
    }

    @Test func envelopesUseAFreshNonceEachTime() throws {
        let key = EnvelopeKey.generate()
        let first = key.seal(Data("entry".utf8), authenticating: Data("position".utf8))
        #expect(first != key.seal(Data("entry".utf8), authenticating: Data("position".utf8)))
        #expect(try key.open(first, authenticating: Data("position".utf8)) == Data("entry".utf8))
        #expect(throws: CryptoFailure.cannotOpen) { try key.open(first, authenticating: Data("elsewhere".utf8)) }
    }

    @Test func theBestCommonSuiteWins() {
        #expect(Suite.best(sharedWith: [Suite(rawValue: 9), .one]) == .one)
        #expect(Suite.best(sharedWith: [Suite(rawValue: 0), Suite(rawValue: 9)]) == nil)
        #expect(throws: CryptoFailure.unsupportedSuite(9)) { try SigningKey(seed: Data(count: 32), suite: Suite(rawValue: 9)) }
    }

    @Test func suiteOneDataKeepsReading() throws {
        let vector = try Vectors.object("suite-1")
        let seed = vector.hex("seed")
        let purpose = Purpose(vector.string("purpose"))
        let message = vector.hex("message")
        let additional = vector.hex("additionalData")
        let signing = try SigningKey(seed: seed)
        let opening = try OpeningKey(seed: seed)
        let envelope = try EnvelopeKey(bytes: seed)
        #expect(signing.verifyingKey.digest.bytes == vector.hex("verifyingKeyDigest"))
        #expect(opening.sealingKey.digest.bytes == vector.hex("sealingKeyDigest"))
        #expect(envelope.digest.bytes == vector.hex("envelopeKeyDigest"))
        #expect(Suite.one.derive(purpose, from: seed, message) == vector.hex("derived"))
        #expect(Suite.one.digest(purpose, message).bytes == vector.hex("digest"))
        let signature = try Wire.decode(Signature.self, from: vector.hex("signature"), limit: 8192)
        #expect(signing.verifyingKey.isValidSignature(signature, for: message, purpose: purpose))
        let sealed = try Wire.decode(Sealed.self, from: vector.hex("sealed"), limit: 8192)
        #expect(try opening.open(sealed, for: purpose, authenticating: additional) == message)
        #expect(try envelope.open(vector.hex("envelope"), authenticating: additional) == message)
        #expect(RecoveryPhrase(root: seed).text == vector.string("recoveryPhrase"))
        #expect(Suite.one.comparisonWords(for: message, count: 4) == vector.string("comparisonWords").split(separator: " ").map(String.init))
    }
}
