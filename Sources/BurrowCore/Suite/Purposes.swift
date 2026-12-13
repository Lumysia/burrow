package struct Purpose: Hashable, Sendable {
    package let label: String

    init(_ label: String) {
        self.label = label
    }
}

extension Purpose {
    package static let mlDSASeed = Purpose("ml-dsa-65 seed")
    package static let ed25519Seed = Purpose("ed25519 seed")
    package static let xWingSeed = Purpose("x-wing seed")
    package static let envelopeKey = Purpose("envelope key")
    package static let hybridSignature = Purpose("hybrid signature")
    package static let sealing = Purpose("sealing")
    package static let verifyingKeyID = Purpose("verifying key id")
    package static let sealingKeyID = Purpose("sealing key id")
    package static let envelopeKeyID = Purpose("envelope key id")
    package static let comparisonWords = Purpose("comparison words")
    package static let linkHandshake = Purpose("link handshake")
    package static let endpointKey = Purpose("endpoint key")
    package static let tlsExporter = Purpose("tls exporter")
    package static let boardDHTKey = Purpose("board dht key")
    package static let boardPkarrKey = Purpose("board pkarr key")
    package static let boardNostrKey = Purpose("board nostr key")
    package static let boardNostrTag = Purpose("board nostr tag")
    package static let announcementTopic = Purpose("announcement topic")
}
