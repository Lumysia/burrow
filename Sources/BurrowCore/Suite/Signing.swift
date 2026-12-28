import Crypto
import Foundation

package struct SigningKey: Sendable {
    package static let seedByteCount = 32

    package let suite: Suite
    package let seed: Data
    private let mlDSA: MLDSA65.PrivateKey
    private let ed25519: Curve25519.Signing.PrivateKey

    package init(seed: Data, suite: Suite = .one) throws(CryptoFailure) {
        try suite.check()
        guard seed.count == Self.seedByteCount else { throw .malformed }
        do {
            mlDSA = try MLDSA65.PrivateKey(seedRepresentation: suite.derive(.mlDSASeed, from: seed), publicKey: nil)
            ed25519 = try Curve25519.Signing.PrivateKey(rawRepresentation: suite.derive(.ed25519Seed, from: seed))
        } catch {
            throw .malformed
        }
        self.suite = suite
        self.seed = seed
    }

    package static func generate() -> SigningKey {
        try! SigningKey(seed: Randomness.bytes(seedByteCount))
    }

    package var verifyingKey: VerifyingKey {
        VerifyingKey(suite: suite, mlDSA: mlDSA.publicKey.rawRepresentation, ed25519: ed25519.publicKey.rawRepresentation)
    }

    package func sign(_ message: Data, for purpose: Purpose) -> Signature {
        let signed = suite.signedMessage(message, for: purpose)
        do {
            return Signature(suite: suite, mlDSA: try mlDSA.signature(for: signed), ed25519: try ed25519.signature(for: signed))
        } catch {
            preconditionFailure("signing with a valid key cannot fail: \(error)")
        }
    }
}

package struct VerifyingKey: Hashable, Sendable, Codable {
    package let suite: Suite
    package let mlDSA: Data
    package let ed25519: Data

    package var digest: Digest { suite.digest(.verifyingKeyID, mlDSA, ed25519) }

    package var person: PersonID { try! PersonID(bytes: suite.digest(.personID, mlDSA, ed25519).bytes) }

    package func isValidSignature(_ signature: Signature, for message: Data, purpose: Purpose) -> Bool {
        guard signature.suite == suite, (try? suite.check()) != nil,
              let mlDSAKey = try? MLDSA65.PublicKey(rawRepresentation: mlDSA),
              let ed25519Key = try? Curve25519.Signing.PublicKey(rawRepresentation: ed25519)
        else { return false }
        let signed = suite.signedMessage(message, for: purpose)
        return mlDSAKey.isValidSignature(signature.mlDSA, for: signed) && ed25519Key.isValidSignature(signature.ed25519, for: signed)
    }
}

package struct Signature: Hashable, Sendable, Codable {
    package let suite: Suite
    package let mlDSA: Data
    package let ed25519: Data
}

extension Suite {
    func signedMessage(_ message: Data, for purpose: Purpose) -> Data {
        framed(.hybridSignature, [Data(purpose.label.utf8), message])
    }
}
