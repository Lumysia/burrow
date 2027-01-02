import BurrowCore
import BurrowShim
import Foundation
import Synchronization

package struct Announcement: Hashable, Sendable {
    package let id: String
    package let author: Data
    package let room: String
    package let content: Data
    package let published: Date
    package let expires: Date

    package init(id: String, author: Data, room: String, content: Data, published: Date, expires: Date) {
        self.id = id
        self.author = author
        self.room = room
        self.content = content
        self.published = published
        self.expires = expires
    }
}

package final class AnnouncementBoard: Sendable {
    private struct Line {
        let nostr: Nostr
        let bridge: ProxyBridge?
    }

    package static let contentLimit = 2048
    package static let defaultWork: UInt8 = 20
    static let kind: UInt16 = 30078
    static let lookBack: TimeInterval = 3600
    private let line: Mutex<Line>
    private let relays: [URL]
    private let proxy: URL?
    private let work: UInt8

    package init(relays: [URL], proxy: URL? = nil, work: UInt8 = defaultWork) async throws(BoardError) {
        line = Mutex(try await Self.opened(relays, proxy))
        self.relays = relays
        self.proxy = proxy
        self.work = work
    }

    package func renew() async {
        guard proxy != nil, let next = try? await Self.opened(relays, proxy) else { return }
        line.withLock { $0 = next }
    }

    private static func opened(_ relays: [URL], _ proxy: URL?) async throws(BoardError) -> Line {
        do {
            let bridge = try await ProxyBridge.started(for: proxy)
            return Line(nostr: try Nostr(relays: relays.map(\.absoluteString), proxy: bridge?.url()), bridge: bridge)
        } catch {
            throw .unreachable
        }
    }

    private var nostr: Nostr { line.withLock { $0.nostr } }

    package static func authorKey(_ secret: Data) -> Data? {
        try? nostrPublicKey(secret: secret)
    }

    package func announce(_ content: Data, room: String, topics: [Data], author secret: Data, until expires: Date) async throws(BoardError) {
        guard content.count <= Self.contentLimit else { throw .tooLarge(limit: Self.contentLimit) }
        let tags = [["d", room], ["expiration", String(Int(expires.timeIntervalSince1970))]] + topics.map { ["t", Self.tag($0)] }
        do {
            try await nostr.publish(secret: secret, kind: Self.kind, tags: tags, content: content.base64EncodedString(), createdAt: UInt64(Date.now.timeIntervalSince1970), work: work)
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
        let valid = events.compactMap { event -> Announcement? in
            guard Self.leadingZeroBits(event.id) >= work,
                  let room = event.tags.first(where: { $0.first == "d" && $0.count > 1 })?[1],
                  let expiry = event.tags.first(where: { $0.first == "expiration" && $0.count > 1 }).flatMap({ TimeInterval($0[1]) }),
                  expiry > now.timeIntervalSince1970,
                  let content = Data(base64Encoded: event.content), content.count <= Self.contentLimit
            else { return nil }
            let published = Date(timeIntervalSince1970: TimeInterval(event.createdAt))
            return Announcement(id: event.id, author: event.author, room: room, content: content, published: published, expires: Date(timeIntervalSince1970: expiry))
        }
        let newest = Dictionary(grouping: valid) { RoomKey(author: $0.author, room: $0.room) }.values.compactMap { versions in
            versions.max { ($0.published, $0.id) < ($1.published, $1.id) }
        }
        return newest.sorted { ($0.published, $0.room) > ($1.published, $1.room) }
    }

    private struct RoomKey: Hashable {
        let author: Data
        let room: String
    }

    static func tag(_ topic: Data) -> String {
        Suite.one.digest(.announcementTopic, topic).bytes.hex
    }

    package static func leadingZeroBits(_ hex: String) -> UInt8 {
        var bits: UInt8 = 0
        for character in hex {
            guard let nibble = character.hexDigitValue else { return 0 }
            guard nibble == 0 else { return bits + UInt8(nibble.leadingZeroBitCount - (Int.bitWidth - 4)) }
            bits += 4
        }
        return bits
    }
}
