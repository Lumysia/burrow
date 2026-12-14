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
    package static let logEntry = Purpose("log entry")
    package static let logEntryID = Purpose("log entry id")
    package static let senderKey = Purpose("sender key")
    package static let entryEnvelope = Purpose("entry envelope")
    package static let personID = Purpose("person id")
    package static let deviceID = Purpose("device id")
    package static let deviceList = Purpose("device list")
    package static let deviceListID = Purpose("device list id")
    package static let boardDHTKey = Purpose("board dht key")
    package static let boardPkarrKey = Purpose("board pkarr key")
    package static let boardNostrKey = Purpose("board nostr key")
    package static let boardNostrTag = Purpose("board nostr tag")
    package static let announcementTopic = Purpose("announcement topic")
    package static let linkCode = Purpose("link code")
    package static let keeperHandover = Purpose("keeper handover")
    package static let rootChange = Purpose("root change")
    package static let friendCode = Purpose("friend code")
    package static let findingSlot = Purpose("finding slot")
    package static let replySlot = Purpose("reply slot")
    package static let doorSlot = Purpose("door slot")
    package static let codeSlot = Purpose("code slot")
    package static let boardRecord = Purpose("board record")
    package static let boardLocator = Purpose("board locator")
    package static let recoverySecret = Purpose("recovery secret")
    package static let recoverySlot = Purpose("recovery slot")
    package static let restoreProof = Purpose("restore proof")
    package static let chunkGear = Purpose("chunk gear")
    package static let groupID = Purpose("group id")
    package static let groupChange = Purpose("group change")
    package static let momentID = Purpose("moment id")
    package static let momentComment = Purpose("moment comment")
}
