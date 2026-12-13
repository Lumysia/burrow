import BurrowCore
import BurrowShim
import Foundation

package struct BoardSlot: Hashable, Sendable {
    package let secret: Data

    package init(secret: Data) {
        self.secret = secret
    }

    func key(_ purpose: Purpose) -> Data {
        Suite.one.derive(purpose, from: secret)
    }
}

package struct BoardRecord: Hashable, Sendable {
    package let sequence: Int64
    package let value: Data

    package init(sequence: Int64, value: Data) {
        self.sequence = sequence
        self.value = value
    }
}

package enum BoardKind: String, Hashable, Sendable, CaseIterable {
    case mainlineDHT = "Mainline DHT"
    case nostr = "Nostr"
    case pkarr = "pkarr"
}

package enum BoardError: Error, Equatable {
    case tooLarge(limit: Int)
    case unreachable
}

package protocol Board: Sendable {
    var kind: BoardKind { get }
    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError)
    func get(_ slot: BoardSlot) async -> [BoardRecord]
    func probe() async -> [NetworkReport.Item]
}

package struct BoardSettings: Hashable, Sendable {
    package var mainlineDHT: Bool
    package var dhtBootstrap: [String]
    package var nostrRelays: [URL]
    package var pkarrRelays: [URL]
    package var proxy: URL?

    package init(mainlineDHT: Bool, dhtBootstrap: [String] = [], nostrRelays: [URL], pkarrRelays: [URL], proxy: URL? = nil) {
        self.mainlineDHT = mainlineDHT
        self.dhtBootstrap = dhtBootstrap
        self.nostrRelays = nostrRelays
        self.pkarrRelays = pkarrRelays
        self.proxy = proxy
    }
}

package final class Boards: Sendable {
    package static let valueLimit = 960
    package let boards: [any Board]
    private let bridge: ProxyBridge?

    init(_ boards: [any Board], bridge: ProxyBridge?) {
        self.boards = boards
        self.bridge = bridge
    }

    package static func start(_ settings: BoardSettings) async throws(BoardError) -> Boards {
        do {
            let bridge = try await ProxyBridge.started(for: settings.proxy)
            var boards: [any Board] = []
            if settings.mainlineDHT, bridge == nil {
                boards.append(DhtBoard(dht: try await Dht.start(bootstrap: settings.dhtBootstrap)))
            }
            if !settings.nostrRelays.isEmpty {
                boards.append(NostrBoard(nostr: try Nostr(relays: settings.nostrRelays.map(\.absoluteString), proxy: bridge?.url())))
            }
            if !settings.pkarrRelays.isEmpty {
                boards.append(PkarrBoard(pkarr: try Pkarr(relays: settings.pkarrRelays.map(\.absoluteString), proxy: bridge?.url())))
            }
            return Boards(boards, bridge: bridge)
        } catch {
            throw .unreachable
        }
    }

    package func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError) {
        guard value.count <= Self.valueLimit else { throw .tooLarge(limit: Self.valueLimit) }
        let stored = await withTaskGroup(of: Bool.self) { group in
            for board in boards {
                group.addTask { (try? await board.put(value, sequence: sequence, at: slot)) != nil }
            }
            return await group.contains(true)
        }
        guard stored else { throw .unreachable }
    }

    package func get(_ slot: BoardSlot) async -> [BoardRecord] {
        let found = await withTaskGroup(of: [BoardRecord].self) { group in
            for board in boards {
                group.addTask { await board.get(slot) }
            }
            return await group.reduce(into: Set<BoardRecord>()) { $0.formUnion($1) }
        }
        return found.sorted { $0.sequence != $1.sequence ? $0.sequence > $1.sequence : $0.value.lexicographicallyPrecedes($1.value) }
    }

    package func probe() async -> [NetworkReport.Item] {
        await withTaskGroup(of: [NetworkReport.Item].self) { group in
            for board in boards {
                group.addTask { await board.probe() }
            }
            return await group.reduce(into: []) { $0 += $1 }.sorted { $0.name < $1.name }
        }
    }
}

extension NetworkReport.Item {
    init(_ kind: BoardKind, _ probe: Probe) {
        self.init(
            name: "\(kind.rawValue) \(probe.target)",
            health: probe.reached ? .working : .failing("no answer"),
            detail: "\(probe.millis) ms"
        )
    }
}

struct DhtBoard: Board {
    let dht: Dht
    var kind: BoardKind { .mainlineDHT }

    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError) {
        do {
            try await dht.put(seed: slot.key(.boardDHTKey), salt: nil, seq: sequence, value: value)
        } catch {
            throw .unreachable
        }
    }

    func get(_ slot: BoardSlot) async -> [BoardRecord] {
        guard let key = try? ed25519PublicKey(seed: slot.key(.boardDHTKey)) else { return [] }
        return await dht.get(public: key, salt: nil).map { BoardRecord(sequence: $0.seq, value: $0.value) }
    }

    func probe() async -> [NetworkReport.Item] {
        [NetworkReport.Item(kind, await dht.probe())]
    }
}

struct PkarrBoard: Board {
    let pkarr: Pkarr
    var kind: BoardKind { .pkarr }

    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError) {
        do {
            _ = try await pkarr.put(seed: slot.key(.boardPkarrKey), seq: sequence, value: value)
        } catch {
            throw .unreachable
        }
    }

    func get(_ slot: BoardSlot) async -> [BoardRecord] {
        guard let key = try? ed25519PublicKey(seed: slot.key(.boardPkarrKey)) else { return [] }
        return await pkarr.get(public: key).map { BoardRecord(sequence: $0.seq, value: $0.value) }
    }

    func probe() async -> [NetworkReport.Item] {
        await pkarr.probe().map { NetworkReport.Item(kind, $0) }
    }
}

struct NostrBoard: Board {
    static let recordKind: UInt16 = 30078
    let nostr: Nostr
    var kind: BoardKind { .nostr }

    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError) {
        var content = withUnsafeBytes(of: sequence.bigEndian) { Data($0) }
        content.append(value)
        do {
            _ = try await nostr.publish(
                secret: slot.key(.boardNostrKey),
                kind: Self.recordKind,
                tags: [["d", Self.tag(slot)]],
                content: content.base64EncodedString(),
                createdAt: UInt64(Date.now.timeIntervalSince1970),
                work: 0
            )
        } catch {
            throw .unreachable
        }
    }

    func get(_ slot: BoardSlot) async -> [BoardRecord] {
        guard let author = try? nostrPublicKey(secret: slot.key(.boardNostrKey)) else { return [] }
        let filter = NostrFilter(kinds: [Self.recordKind], authors: [author], tag: NostrTagFilter(letter: "d", values: [Self.tag(slot)]), since: nil, limit: 8)
        let events = (try? await nostr.query(filter: filter)) ?? []
        return events.compactMap { event in
            guard let content = Data(base64Encoded: event.content), content.count >= 8 else { return nil }
            let sequence = content.prefix(8).reduce(Int64(0)) { $0 << 8 | Int64($1) }
            return BoardRecord(sequence: sequence, value: Data(content.dropFirst(8)))
        }
    }

    func probe() async -> [NetworkReport.Item] {
        await nostr.probe().map { NetworkReport.Item(kind, $0) }
    }

    static func tag(_ slot: BoardSlot) -> String {
        slot.key(.boardNostrTag).hex
    }
}

extension Data {
    var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
