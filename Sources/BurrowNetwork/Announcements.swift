import BurrowCore
import BurrowShim
import Foundation

package struct Announcement: Hashable, Sendable {
    package let author: Data
    package let room: String
    package let content: Data
    package let expires: Date
}

package struct AnnouncementBoard: Sendable {
    package static let contentLimit = 1024
    package static let defaultWork: UInt8 = 20
    static let kind: UInt16 = 30078
    static let lookBack: TimeInterval = 3600
    private let nostr: Nostr
    private let bridge: ProxyBridge?
    private let work: UInt8

    package init(relays: [URL], proxy: URL? = nil, work: UInt8 = defaultWork) async throws(BoardError) {
        do {
            bridge = try await ProxyBridge.started(for: proxy)
            nostr = try Nostr(relays: relays.map(\.absoluteString), proxy: bridge?.url())
        } catch {
            throw .unreachable
        }
        self.work = work
    }

    package static func authorKey(_ secret: Data) -> Data? {
        try? nostrPublicKey(secret: secret)
    }

    package func announce(_ content: Data, room: String, topics: [Data], author secret: Data, until expires: Date) async throws(BoardError) {
        guard content.count <= Self.contentLimit else { throw .tooLarge(limit: Self.contentLimit) }
        let tags = [["d", room], ["expiration", String(Int(expires.timeIntervalSince1970))]] + topics.map { ["t", Self.tag($0)] }
        do {
            _ = try await nostr.publish(secret: secret, kind: Self.kind, tags: tags, content: content.base64EncodedString(), createdAt: UInt64(Date.now.timeIntervalSince1970), work: work)
        } catch {
            throw .unreachable
        }
    }

    package func list(_ topic: Data, now: Date = .now) async -> [Announcement] {
        let filter = NostrFilter(
            kinds: [Self.kind],
            authors: [],
            tag: NostrTagFilter(letter: "t", values: [Self.tag(topic)]),
            since: UInt64(max(0, now.timeIntervalSince1970 - Self.lookBack)),
            limit: 64
        )
        let events = (try? await nostr.query(filter: filter)) ?? []
        return events.compactMap { event in
            guard Self.leadingZeroBits(event.id) >= work,
                  let room = event.tags.first(where: { $0.first == "d" && $0.count > 1 })?[1],
                  let expiry = event.tags.first(where: { $0.first == "expiration" && $0.count > 1 }).flatMap({ TimeInterval($0[1]) }),
                  expiry > now.timeIntervalSince1970,
                  let content = Data(base64Encoded: event.content), content.count <= Self.contentLimit
            else { return nil }
            return Announcement(author: event.author, room: room, content: content, expires: Date(timeIntervalSince1970: expiry))
        }
    }

    static func tag(_ topic: Data) -> String {
        Suite.one.digest(.announcementTopic, topic).bytes.hex
    }

    static func leadingZeroBits(_ hex: String) -> UInt8 {
        var bits: UInt8 = 0
        for character in hex {
            guard let nibble = character.hexDigitValue else { return 0 }
            guard nibble == 0 else { return bits + UInt8(nibble.leadingZeroBitCount - (Int.bitWidth - 4)) }
            bits += 4
        }
        return bits
    }
}
