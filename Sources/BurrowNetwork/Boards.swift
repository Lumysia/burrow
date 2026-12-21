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
    static let trace = Trace(.relays)
    package let boards: [any Board]
    private let bridge: ProxyBridge?

    package static let answerGrace: Duration = .seconds(1)

    init(_ boards: [any Board], bridge: ProxyBridge?) {
        self.boards = boards
        self.bridge = bridge
    }

    package convenience init(_ boards: [any Board]) {
        self.init(boards, bridge: nil)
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
        let results = await withTaskGroup(of: (BoardKind, Bool, Int64).self) { group in
            for board in boards {
                group.addTask {
                    let start = ContinuousClock.now
                    let stored = (try? await board.put(value, sequence: sequence, at: slot)) != nil
                    return (board.kind, stored, start.millisecondsSince)
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let stored = results.contains { $0.1 }
        Self.trace.note("put \(stored ? "stored" : "failed"): \(results.map { "\($0.0.rawValue) \($0.1 ? "ok" : "failed") \($0.2) ms" }.sorted().joined(separator: ", "))")
        guard stored else { throw .unreachable }
    }

    package func get(_ slot: BoardSlot) async -> [BoardRecord] {
        let gathering = Gathering(asking: boards.map(\.kind), grace: Self.answerGrace)
        for board in boards {
            Task {
                let start = ContinuousClock.now
                let records = await board.get(slot)
                await gathering.add(board.kind, records, millis: start.millisecondsSince)
            }
        }
        return await gathering.settled()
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

private actor Gathering {
    private let asking: [BoardKind]
    private let grace: Duration
    private let start = ContinuousClock.now
    private var answers: [(kind: BoardKind, records: [BoardRecord], millis: Int64)] = []
    private var result: [BoardRecord]?
    private var waiters: [CheckedContinuation<[BoardRecord], Never>] = []
    private var timing = false

    init(asking: [BoardKind], grace: Duration) {
        self.asking = asking
        self.grace = grace
        if asking.isEmpty { result = [] }
    }

    func add(_ kind: BoardKind, _ records: [BoardRecord], millis: Int64) {
        answers.append((kind, records, millis))
        if let result {
            let newest = result.first?.sequence ?? .min
            if let late = records.map(\.sequence).max(), late > newest {
                Boards.trace.problem("get: \(kind.rawValue) answered in \(millis) ms with sequence \(late), newer than the \(newest) already returned")
            }
            return
        }
        if answers.count == asking.count {
            settle()
        } else if !records.isEmpty, !timing {
            timing = true
            let grace = grace
            Task {
                try? await Task.sleep(for: grace)
                self.settle()
            }
        }
    }

    func settled() async -> [BoardRecord] {
        if let result { return result }
        return await withCheckedContinuation { waiters.append($0) }
    }

    private func settle() {
        guard result == nil else { return }
        let found = answers.reduce(into: Set<BoardRecord>()) { $0.formUnion($1.records) }
        let sorted = found.sorted { $0.sequence != $1.sequence ? $0.sequence > $1.sequence : $0.value.lexicographicallyPrecedes($1.value) }
        result = sorted
        var pending = asking
        for answer in answers {
            if let index = pending.firstIndex(of: answer.kind) { pending.remove(at: index) }
        }
        Boards.trace.note("get \(found.count) records in \(start.millisecondsSince) ms: \(answers.map { "\($0.kind.rawValue) \($0.records.count) in \($0.millis) ms" }.sorted().joined(separator: ", "))\(pending.map { ", \($0.rawValue) still asking" }.joined())")
        for waiter in waiters { waiter.resume(returning: sorted) }
        waiters = []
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
        let dht = dht
        let seed = slot.key(.boardDHTKey)
        do {
            guard try await within(LinkProtocol.boardLimit, { try await dht.put(seed: seed, salt: nil, seq: sequence, value: value) }) != nil else { throw BoardError.unreachable }
        } catch {
            throw .unreachable
        }
    }

    func get(_ slot: BoardSlot) async -> [BoardRecord] {
        guard let key = try? ed25519PublicKey(seed: slot.key(.boardDHTKey)) else { return [] }
        let dht = dht
        let found = (try? await within(LinkProtocol.boardLimit) { await dht.get(public: key, salt: nil).map { BoardRecord(sequence: $0.seq, value: $0.value) } }) ?? nil
        return found ?? []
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
