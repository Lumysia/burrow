import Crypto
import Foundation

package struct Suite: RawRepresentable, Hashable, Comparable, Sendable, Codable {
    package let rawValue: UInt16

    package init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    package static let one = Suite(rawValue: 1)
    package static let spoken: [Suite] = [.one]
    package static let oldest: Suite = .one

    package static func best(sharedWith theirs: [Suite]) -> Suite? {
        spoken.filter { $0 >= oldest && theirs.contains($0) }.max()
    }

    package func check() throws(CryptoFailure) {
        guard self >= Self.oldest, Self.spoken.contains(self) else { throw .unsupportedSuite(rawValue) }
    }

    package static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

package enum CryptoFailure: Error, Equatable, Sendable {
    case unsupportedSuite(UInt16)
    case malformed
    case cannotOpen
}

package struct Purpose: Hashable, Sendable {
    package let label: String

    package init(_ label: String) {
        self.label = label
    }
}

extension Purpose {
    static let mlDSASeed = Purpose("ml-dsa-65 seed")
    static let ed25519Seed = Purpose("ed25519 seed")
    static let hybridSignature = Purpose("hybrid signature")
    static let verifyingKey = Purpose("verifying key")
    static let sealingKey = Purpose("sealing key")
    static let envelopeKey = Purpose("envelope key")
    static let comparisonWords = Purpose("comparison words")
}

package struct Digest: Hashable, Comparable, Sendable, Codable {
    package let suite: Suite
    package let bytes: Data

    package static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.suite == rhs.suite ? lhs.bytes.lexicographicallyPrecedes(rhs.bytes) : lhs.suite < rhs.suite
    }
}

extension Suite {
    package func digest(_ purpose: Purpose, _ parts: Data...) -> Digest {
        Digest(suite: self, bytes: Data(SHA256.hash(data: framed(purpose, parts))))
    }

    package func derive(_ purpose: Purpose, from secret: Data, _ parts: Data..., byteCount: Int = 32) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: Data("burrow suite \(rawValue)".utf8),
            info: framed(purpose, parts),
            outputByteCount: byteCount
        )
        return key.withUnsafeBytes { Data($0) }
    }

    func framed(_ purpose: Purpose, _ parts: [Data]) -> Data {
        var data = Data("burrow".utf8)
        data.append(contentsOf: withUnsafeBytes(of: rawValue.bigEndian) { Data($0) })
        for part in [Data(purpose.label.utf8)] + parts {
            data.append(contentsOf: withUnsafeBytes(of: UInt64(part.count).bigEndian) { Data($0) })
            data.append(part)
        }
        return data
    }
}
