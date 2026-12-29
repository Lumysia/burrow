import Crypto
import Foundation

package struct OpeningKey: Sendable {
    package static let seedByteCount = 32

    package let suite: Suite
    package let seed: Data
    private let key: XWingMLKEM768X25519.PrivateKey

    package init(seed: Data, suite: Suite = .one) throws(CryptoFailure) {
        try suite.check()
        guard seed.count == Self.seedByteCount else { throw .malformed }
        do {
            key = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: suite.derive(.xWingSeed, from: seed), publicKey: nil)
        } catch {
            throw .malformed
        }
        self.suite = suite
        self.seed = seed
    }

    package static func generate() -> OpeningKey {
        try! OpeningKey(seed: Randomness.bytes(seedByteCount))
    }

    package var sealingKey: SealingKey {
        SealingKey(suite: suite, bytes: key.publicKey.rawRepresentation)
    }

    package func open(_ sealed: Sealed, for purpose: Purpose, authenticating additionalData: Data) throws(CryptoFailure) -> Data {
        guard sealed.suite == suite else { throw .cannotOpen }
        do {
            var recipient = try HPKE.Recipient(
                privateKey: key,
                ciphersuite: suite.hpke,
                info: suite.framed(.sealing, [Data(purpose.label.utf8)]),
                encapsulatedKey: sealed.encapsulated
            )
            return try recipient.open(sealed.ciphertext, authenticating: additionalData)
        } catch {
            throw .cannotOpen
        }
    }
}

package struct SealingKey: Hashable, Sendable, Codable {
    package let suite: Suite
    package let bytes: Data

    package var digest: Digest { suite.digest(.sealingKeyID, bytes) }

    package func seal(_ plaintext: Data, for purpose: Purpose, authenticating additionalData: Data) throws(CryptoFailure) -> Sealed {
        try suite.check()
        do {
            let recipientKey = try XWingMLKEM768X25519.PublicKey(rawRepresentation: bytes)
            var sender = try HPKE.Sender(
                recipientKey: recipientKey,
                ciphersuite: suite.hpke,
                info: suite.framed(.sealing, [Data(purpose.label.utf8)])
            )
            let ciphertext = try sender.seal(plaintext, authenticating: additionalData)
            return Sealed(suite: suite, encapsulated: sender.encapsulatedKey, ciphertext: ciphertext)
        } catch {
            throw .malformed
        }
    }
}

package struct Sealed: Hashable, Sendable, Codable {
    package let suite: Suite
    package let encapsulated: Data
    package let ciphertext: Data
}

package struct EnvelopeKey: Sendable {
    package static let seedByteCount = 32

    package let suite: Suite
    package let seed: Data
    private let key: SymmetricKey

    package init(seed: Data, suite: Suite = .one) throws(CryptoFailure) {
        try suite.check()
        guard seed.count == Self.seedByteCount else { throw .malformed }
        self.suite = suite
        self.seed = seed
        key = SymmetricKey(data: suite.derive(.envelopeKey, from: seed))
    }

    package static func generate() -> EnvelopeKey {
        try! EnvelopeKey(seed: Randomness.bytes(seedByteCount))
    }

    package var digest: Digest { suite.digest(.envelopeKeyID, seed) }

    package func seal(_ plaintext: Data, authenticating additionalData: Data) -> Data {
        do {
            return try ChaChaPoly.seal(plaintext, using: key, authenticating: additionalData).combined
        } catch {
            preconditionFailure("sealing with a valid key cannot fail: \(error)")
        }
    }

    package func open(_ combined: Data, authenticating additionalData: Data) throws(CryptoFailure) -> Data {
        do {
            return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: combined), using: key, authenticating: additionalData)
        } catch {
            throw .cannotOpen
        }
    }
}

extension EnvelopeKey {
    package static let overhead = 28
    package static let lengthBytes = 2

    package func seal(_ bytes: Data, paddedTo size: Int, authenticating additionalData: Data) -> Data? {
        guard let length = UInt16(exactly: bytes.count), bytes.count + Self.lengthBytes <= size else { return nil }
        var plain = withUnsafeBytes(of: length.bigEndian) { Data($0) } + bytes
        plain.append(Data(count: size - plain.count))
        return seal(plain, authenticating: additionalData)
    }

    package func open(_ combined: Data, paddedTo size: Int, authenticating additionalData: Data) -> Data? {
        guard combined.count == size + Self.overhead, let plain = try? open(combined, authenticating: additionalData) else { return nil }
        let length = Int(plain[plain.startIndex]) << 8 | Int(plain[plain.startIndex + 1])
        guard length + Self.lengthBytes <= plain.count else { return nil }
        return plain.dropFirst(Self.lengthBytes).prefix(length)
    }
}

extension Suite {
    var hpke: HPKE.Ciphersuite { .XWingMLKEM768X25519_SHA256_AES_GCM_256 }
}
