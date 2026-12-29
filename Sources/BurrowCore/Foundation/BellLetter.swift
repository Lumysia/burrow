import Foundation

package struct BellLetter: Hashable, Sendable, Codable {
    package static let mediaTypeBytes = 100
    static let plainBytes = BellKey.sealedBytes - EnvelopeKey.overhead
    static let capacity = plainBytes - EnvelopeKey.lengthBytes

    package let group: GroupID?
    package let author: DeviceID
    package let sequence: UInt64
    package let time: UInt64
    package private(set) var content: MessageContent?
    package private(set) var isCut = false
    package let attachments: [String]

    package init(group: GroupID?, author: DeviceID, sequence: UInt64, time: UInt64, content: MessageContent, attachments: [String]) {
        self.group = group
        self.author = author
        self.sequence = sequence
        self.time = time
        self.content = content
        self.attachments = attachments.prefix(Limits.attachments).map { $0.utf8.count <= Self.mediaTypeBytes ? $0 : "application/octet-stream" }
    }

    var fitted: Data? {
        guard let whole = try? Wire.encode(self) else { return nil }
        guard whole.count > Self.capacity else { return whole }
        var short = self
        short.isCut = true
        guard case .text(let text) = content else {
            short.content = nil
            return try? Wire.encode(short)
        }
        let room = Self.capacity - (whole.count - text.utf8.count)
        var end = text.startIndex, used = 0
        while end < text.endIndex {
            let next = text.index(after: end)
            used += text[end..<next].utf8.count
            guard used <= room else { break }
            end = next
        }
        short.content = .text(String(text[..<end]))
        return try? Wire.encode(short)
    }
}

package struct BellKey: Hashable, Sendable {
    package static let byteCount = 32
    package static let sealedBytes = 2880

    package let bytes: Data

    package init?(_ bytes: Data) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    package init(of secret: Data, for friend: PersonID) {
        bytes = Suite.one.derive(.bellKey, from: secret, friend.bytes, byteCount: Self.byteCount)
    }

    private var envelope: EnvelopeKey { try! EnvelopeKey(seed: Suite.one.derive(.bell, from: bytes)) }

    package func seal(_ letter: BellLetter) -> Data? {
        letter.fitted.flatMap { envelope.seal($0, paddedTo: BellLetter.plainBytes, authenticating: Data()) }
    }

    package func open(_ bell: Data) -> BellLetter? {
        envelope.open(bell, paddedTo: BellLetter.plainBytes, authenticating: Data())
            .flatMap { try? Wire.decode(BellLetter.self, from: $0, limit: BellLetter.capacity) }
    }
}
