import BurrowCore
import Foundation

package struct RootKey: Sendable {
    package let seed: Data
    package let signer: SigningKey

    package init(seed: Data) throws(CryptoFailure) {
        guard seed.count == RecoveryPhrase.rootByteCount else { throw .malformed }
        self.seed = seed
        signer = try SigningKey(seed: seed)
    }

    package init(_ phrase: RecoveryPhrase) {
        try! self.init(seed: phrase.root)
    }

    package static func generate() -> RootKey {
        try! RootKey(seed: Randomness.bytes(RecoveryPhrase.rootByteCount))
    }

    package var phrase: RecoveryPhrase { RecoveryPhrase(root: seed) }

    package var verifyingKey: VerifyingKey { signer.verifyingKey }

    package var person: PersonID { verifyingKey.person }
}

extension VerifyingKey {
    package var person: PersonID {
        try! PersonID(bytes: suite.digest(.personID, mlDSA, ed25519).bytes)
    }
}
