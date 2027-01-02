import BurrowCore
import BurrowShim
import Foundation
import Synchronization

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

package struct BoardSilence: Error, Hashable {
    package let reason: String

    package init(reason: String) {
        self.reason = reason
    }

    init(_ error: any Error) {
        reason = switch error {
        case let silence as BoardSilence: silence.reason
        case ShimError.Invalid(let reason), ShimError.Unreachable(let reason), ShimError.Closed(let reason), ShimError.Failed(let reason): reason
        default: "\(error)"
        }
    }
}

package struct BoardReading: Hashable, Sendable {
    package var records: [BoardRecord]
    package var silences: [BoardSilence]

    package init(records: [BoardRecord], silences: [BoardSilence] = []) {
        self.records = records
        self.silences = silences
    }
}

package protocol Board: Sendable {
    var kind: BoardKind { get }
    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError)
    func get(_ slot: BoardSlot) async throws(BoardSilence) -> [BoardRecord]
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
    private struct Running {
        var boards: [any Board]
        var bridge: ProxyBridge?
    }

    private let running: Mutex<Running>
    private let settings: BoardSettings?

    package static let answerGrace: Duration = .seconds(1)

    private init(_ running: Running, settings: BoardSettings?) {
        self.running = Mutex(running)
        self.settings = settings
    }

    package var boards: [any Board] { running.withLock { $0.boards } }

    package var bridge: ProxyBridge? { running.withLock { $0.bridge } }

    package func setMainlineDHT(_ isOn: Bool) async throws(BoardError) {
        guard isOn, bridge == nil else { return running.withLock { $0.boards.removeAll { $0.kind == .mainlineDHT } } }
        guard !boards.contains(where: { $0.kind == .mainlineDHT }) else { return }
        let board: DhtBoard
        do { board = DhtBoard(dht: try await Dht.start(bootstrap: settings?.dhtBootstrap ?? [])) } catch { throw .unreachable }
        running.withLock { running in
            if !running.boards.contains(where: { $0.kind == .mainlineDHT }) { running.boards.insert(board, at: 0) }
        }
    }

    package convenience init(_ boards: [any Board]) {
        self.init(Running(boards: boards), settings: nil)
    }

    package static func start(_ settings: BoardSettings) async throws(BoardError) -> Boards {
        Boards(try await opened(settings), settings: settings)
    }

    package func renew() async {
        guard bridge != nil, let settings, let next = try? await Self.opened(settings) else { return }
        running.withLock { $0 = next }
    }

    private static func opened(_ settings: BoardSettings) async throws(BoardError) -> Running {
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
            return Running(boards: boards, bridge: bridge)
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

    package func answers(_ slot: BoardSlot) -> AsyncStream<BoardReading> {
        let (answers, answer) = AsyncStream<BoardReading>.makeStream()
        Task { [boards] in
            let start = ContinuousClock.now
            let notes = await withTaskGroup(of: String.self) { group in
                for board in boards {
                    group.addTask {
                        do throws(BoardSilence) {
                            let records = try await board.get(slot)
                            answer.yield(BoardReading(records: records))
                            return "\(board.kind.rawValue) \(records.count) in \(start.millisecondsSince) ms"
                        } catch {
                            let silence = BoardSilence(reason: "\(board.kind.rawValue): \(error.reason)")
                            answer.yield(BoardReading(records: [], silences: [silence]))
                            return "\(board.kind.rawValue) failed in \(start.millisecondsSince) ms (\(error.reason))"
                        }
                    }
                }
                return await group.reduce(into: []) { $0.append($1) }
            }
            answer.finish()
            Self.trace.note("get: \(notes.joined(separator: ", "))")
        }
        return answers
    }

    package func read(_ slot: BoardSlot) async -> BoardReading {
        let (steps, deliver) = AsyncStream<BoardReading?>.makeStream()
        let answers = answers(slot)
        let reading = Task {
            for await answer in answers { deliver.yield(answer) }
            deliver.finish()
        }
        var found = Set<BoardRecord>()
        var silences: [BoardSilence] = []
        var grace: Task<Void, Never>?
        for await step in steps {
            guard let answer = step else { break }
            found.formUnion(answer.records)
            silences += answer.silences
            guard grace == nil, !found.isEmpty else { continue }
            grace = Task {
                try? await Task.sleep(for: Self.answerGrace)
                deliver.yield(nil)
            }
        }
        grace?.cancel()
        reading.cancel()
        let records = found.sorted { $0.sequence != $1.sequence ? $0.sequence > $1.sequence : $0.value.lexicographicallyPrecedes($1.value) }
        return BoardReading(records: records, silences: silences.sorted { $0.reason < $1.reason })
    }

    package func dhtNodes() async -> Int? {
        for case let board as DhtBoard in boards { return Int(clamping: await board.dht.nodes()) }
        return nil
    }

    func nostrLatency(of url: URL) async -> Duration? {
        for case let board as NostrBoard in boards { return await board.nostr.probe(relay: url.absoluteString).map { .milliseconds($0) } }
        return nil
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

    func get(_ slot: BoardSlot) async throws(BoardSilence) -> [BoardRecord] {
        let dht = dht
        do {
            let key = try ed25519PublicKey(seed: slot.key(.boardDHTKey))
            let found = try await within(LinkProtocol.boardLimit) { try await dht.get(public: key, salt: nil).map { BoardRecord(sequence: $0.seq, value: $0.value) } }
            guard let found else { throw BoardSilence(reason: "no answer in \(LinkProtocol.boardLimit.components.seconds) s") }
            return found
        } catch {
            throw BoardSilence(error)
        }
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

    func get(_ slot: BoardSlot) async throws(BoardSilence) -> [BoardRecord] {
        do {
            return try await pkarr.get(public: ed25519PublicKey(seed: slot.key(.boardPkarrKey))).map { BoardRecord(sequence: $0.seq, value: $0.value) }
        } catch {
            throw BoardSilence(error)
        }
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
            try await nostr.publish(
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

    func get(_ slot: BoardSlot) async throws(BoardSilence) -> [BoardRecord] {
        let events: [NostrEvent]
        do {
            let author = try nostrPublicKey(secret: slot.key(.boardNostrKey))
            events = try await nostr.query(filter: NostrFilter(kinds: [Self.recordKind], authors: [author], tag: NostrTagFilter(letter: "d", values: [Self.tag(slot)]), since: nil, limit: 8))
        } catch {
            throw BoardSilence(error)
        }
        return events.compactMap { event in
            guard let content = Data(base64Encoded: event.content), content.count >= 8 else { return nil }
            let sequence = content.prefix(8).reduce(Int64(0)) { $0 << 8 | Int64($1) }
            return BoardRecord(sequence: sequence, value: Data(content.dropFirst(8)))
        }
    }

    static func tag(_ slot: BoardSlot) -> String {
        slot.key(.boardNostrTag).hex
    }
}
