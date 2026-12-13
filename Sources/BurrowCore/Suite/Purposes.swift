package struct Purpose: Hashable, Sendable {
    package let label: String

    init(_ label: String) {
        self.label = label
    }
}

extension Purpose {
    static let mlDSASeed = Purpose("ml-dsa-65 seed")
    static let ed25519Seed = Purpose("ed25519 seed")
    static let xWingSeed = Purpose("x-wing seed")
    static let envelopeKey = Purpose("envelope key")
    static let hybridSignature = Purpose("hybrid signature")
    static let sealing = Purpose("sealing")
    static let verifyingKeyID = Purpose("verifying key id")
    static let sealingKeyID = Purpose("sealing key id")
    static let envelopeKeyID = Purpose("envelope key id")
    static let comparisonWords = Purpose("comparison words")
}
