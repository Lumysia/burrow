import BurrowChats
import BurrowCore
import BurrowFriends
import BurrowSync
import Foundation

package actor Notes {
    private struct Stored: Hashable {
        let bytes: Data
        let slots: [FindingSlot]
    }

    static let republish: Duration = .seconds(45 * 60)

    private let me: PeerDevice
    private let engine: SyncEngine
    private let membership: any Membership
    private let chats: Chats
    private let boards: any FindingBoards
    package nonisolated let book: NoteBook
    private let delay: Duration
    private let now: @Sendable () -> UInt64
    private var waiting: [LogScope: Task<Void, Never>] = [:]
    private var unstored: Set<LogScope> = []
    private var stored: [LogScope: Stored] = [:]
    private var renewing: Set<LogScope> = []
    private var tried: [LogScope: Set<Note>] = [:]
    private var started: UInt64 = 0
    private var sequences: [LogScope: Int64] = [:]
    private var watchers: [Task<Void, Never>] = []

    package init(me: PeerDevice, engine: SyncEngine, store: Store, membership: any Membership, chats: Chats, boards: any FindingBoards, delay: Duration = .seconds(30), now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.chats = chats
        self.boards = boards
        self.delay = delay
        self.now = now
        book = NoteBook(me: me.person, store: store)
    }

    package func start() async throws(BurrowError) {
        try await engine.register([NoteKey.kind, NotedMark.kind])
        started = now()
        let grown = await engine.grown()
        watchers = [
            Task { [weak self] in
                for await scope in grown { await self?.grew(scope) }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.republish)
                    guard !Task.isCancelled else { return }
                    await self?.publishEverywhere()
                }
            },
        ]
        for scope in await pairs() { await renewKey(in: scope) }
    }

    package func catchUp() async {
        let start = ContinuousClock.now
        let scopes = await pairs()
        var wanted: [(LogScope, FindingSlot)] = []
        for scope in scopes {
            await renewKey(in: scope)
            wanted += await slots(in: scope)
        }
        var found: [LogScope: [(sequence: Int64, sheet: NoteSheet)]] = [:]
        for await (scope, sheets) in fetch(wanted) where !sheets.isEmpty {
            found[scope, default: []] += sheets
            await take(found[scope] ?? [], in: scope)
        }
        await publish(scopes)
        Trace(.delivery).note("notes catch-up: \(scopes.count) pairs, \(wanted.count) slots read, \(found.values.reduce(0) { $0 + $1.count }) sheets found in \(start.millisecondsSince) ms")
    }

    package func offerUnstored() async {
        await publish(Array(unstored))
    }

    package func handOver() async {
        var fresh: [LogScope] = []
        for scope in await pairs() {
            let notes = await sheet(in: scope, for: await others(in: scope)).notes
            if notes.contains(where: { $0.dot.device == me.device && $0.time >= started && !(tried[scope] ?? []).contains($0) }) { fresh.append(scope) }
        }
        for scope in fresh {
            waiting.removeValue(forKey: scope)?.cancel()
            await renewKey(in: scope)
        }
        await publish(fresh, again: false)
    }

    private func sheet(in scope: LogScope, for others: [PeerDevice]) async -> NoteSheet {
        book.sheet(in: scope, above: await delivered(to: others, in: scope), holding: await holding(in: scope), now: now())
    }

    package func close() {
        for task in watchers + waiting.values { task.cancel() }
        watchers = []
        waiting = [:]
    }

    private func pairs() async -> [LogScope] {
        await membership.scopes().filter { if case .pair = $0 { true } else { false } }
    }

    private func grew(_ scope: LogScope) async {
        guard case .pair = scope else { return }
        await renewKey(in: scope)
        guard waiting[scope] == nil else { return }
        waiting[scope] = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.publishWaited(scope)
        }
    }

    private func publishWaited(_ scope: LogScope) async {
        waiting[scope] = nil
        await publish(scope)
    }

    private func publishEverywhere() async {
        await publish(await pairs())
    }

    private func publish(_ scopes: [LogScope], again: Bool = true) async {
        await withTaskGroup { group in
            for scope in scopes { group.addTask { await self.publish(scope, again: again) } }
        }
    }

    private func renewKey(in scope: LogScope) async {
        let newest = book.keys(of: me.device, in: scope, now: now()).first
        guard newest.map({ now() >= $0.time + NoteBook.keyRenewal }) ?? true, renewing.insert(scope).inserted else { return }
        defer { renewing.remove(scope) }
        _ = try? await engine.append(AppPayload(kind: NoteKey.kind.name, version: 1, bytes: Randomness.bytes(32)), to: scope)
    }

    private func others(in scope: LogScope) async -> [PeerDevice] {
        guard case .pair(let other) = scope.scope(for: me.person) else { return [] }
        return await membership.devices(in: scope).filter { $0.isActive && $0.peer.person == other }.map(\.peer)
    }

    private func holding(in scope: LogScope) async -> [DeviceID: UInt64] {
        Dictionary((try? await engine.contiguous(in: scope))?.map { ($0.device, $0.sequence) } ?? [], uniquingKeysWith: max)
    }

    private func delivered(to others: [PeerDevice], in scope: LogScope) async -> [DeviceID: UInt64] {
        var delivered: [DeviceID: UInt64] = [:]
        if case .maximum(let values) = try? await engine.state(of: NotedMark.kind.name) {
            for (key, through) in values {
                guard let key = try? Wire.decode(LogKey.self, from: key, limit: NotedMark.kind.maximumBytes), key.scope == scope else { continue }
                delivered[key.author] = through
            }
        }
        let readers = Set(others.map(\.device))
        for device in await membership.devices(in: scope) where device.peer.person == me.person {
            let held = (try? await engine.holders(of: device.peer.device, in: scope)) ?? [:]
            let most = held.filter { readers.contains($0.key) }.values.max() ?? 0
            delivered[device.peer.device] = max(delivered[device.peer.device] ?? 0, most)
        }
        return delivered
    }

    private func publish(_ scope: LogScope, again: Bool = true) async {
        let others = await others(in: scope)
        let keys = book.keys(of: me.device, in: scope, now: now())
        guard !others.isEmpty, let newest = keys.first else { return }
        let sheet = await sheet(in: scope, for: others)
        guard !(sheet.notes.isEmpty && sheet.acks.isEmpty), let bytes = sheet.bytes else { return }
        let held = (try? await engine.holders(of: me.device, in: scope)) ?? [:]
        let everyoneHasNewest = others.allSatisfy { (held[$0.device] ?? 0) >= newest.sequence }
        let day = FindingSlot.day(at: now())
        let content = Stored(bytes: bytes, slots: (everyoneHasNewest ? [newest] : keys).map { FindingSlot.note($0.secret, day: day) })
        guard again || stored[scope] != content else { return }
        let sequence = max(Int64(clamping: now()), (sequences[scope] ?? 0) + 1)
        sequences[scope] = sequence
        let isStored = await withTaskGroup(of: Bool.self) { [boards] group in
            for slot in content.slots {
                guard let sealed = slot.seal(bytes) else { continue }
                group.addTask { (try? await boards.put(sealed, sequence: sequence, at: slot.board)) != nil }
            }
            return await group.allSatisfy(\.self)
        }
        stored[scope] = isStored ? content : nil
        tried[scope] = Set(sheet.notes)
        if isStored { unstored.remove(scope) } else { unstored.insert(scope) }
    }

    private func slots(in scope: LogScope) async -> [(LogScope, FindingSlot)] {
        let day = FindingSlot.day(at: now())
        return await others(in: scope).compactMap { book.keys(of: $0.device, in: scope, now: now()).first }.flatMap { key in
            [(scope, FindingSlot.note(key.secret, day: day)), (scope, FindingSlot.note(key.secret, day: day - 1))]
        }
    }

    private func fetch(_ wanted: [(LogScope, FindingSlot)]) -> AsyncStream<(LogScope, [(sequence: Int64, sheet: NoteSheet)])> {
        let (found, tell) = AsyncStream<(LogScope, [(sequence: Int64, sheet: NoteSheet)])>.makeStream()
        Task { [boards] in
            await withTaskGroup { group in
                for (scope, slot) in wanted {
                    group.addTask {
                        for await answer in boards.answers(slot.board) {
                            tell.yield((scope, answer.records.compactMap { record in
                                slot.opened(record.value).flatMap { try? Wire.decode(NoteSheet.self, from: $0, limit: FindingSlot.capacity) }.map { (record.sequence, $0) }
                            }))
                        }
                    }
                }
            }
            tell.finish()
        }
        return found
    }

    private func take(_ found: [(sequence: Int64, sheet: NoteSheet)], in scope: LogScope) async {
        guard !found.isEmpty else { return }
        let sheets = found.map(\.sheet)
        let others = await others(in: scope)
        let theirs = Set(others.map(\.device))
        let mine = Set(await membership.devices(in: scope).filter { $0.peer.person == me.person }.map(\.peer.device))
        let holding = await holding(in: scope)
        var newest: [Dot: (rank: Int64, withdrawn: Bool, note: Note)] = [:]
        for (sequence, sheet) in found {
            for note in sheet.notes where theirs.contains(note.dot.device) && note.dot.sequence > holding[note.dot.device] ?? 0 {
                let candidate = (rank: sequence, withdrawn: note.payload == nil, note: note)
                guard let known = newest[note.dot] else {
                    newest[note.dot] = candidate
                    continue
                }
                if (candidate.withdrawn ? 1 : 0, candidate.rank) > (known.withdrawn ? 1 : 0, known.rank) { newest[note.dot] = candidate }
            }
        }
        var taken: [DeviceID: UInt64] = [:]
        var stopped: Set<DeviceID> = []
        for note in newest.values.map(\.note).sorted(by: { ($0.dot.device, $0.dot.sequence) < ($1.dot.device, $1.dot.sequence) }) where !stopped.contains(note.dot.device) {
            if await chats.receiveNote(in: scope, dot: note.dot, time: note.hybridTime, payload: note.payload) {
                taken[note.dot.device] = note.dot.sequence
            } else {
                stopped.insert(note.dot.device)
            }
        }
        book.acknowledge(taken.map { Dot(device: $0.key, sequence: $0.value) }, in: scope, at: now())
        var acked: [DeviceID: UInt64] = [:]
        for ack in sheets.flatMap(\.acks) where mine.contains(ack.device) { acked[ack.device] = max(acked[ack.device] ?? 0, ack.sequence) }
        guard !acked.isEmpty else { return }
        let floor = await delivered(to: others, in: scope)
        for (author, sequence) in acked {
            let through = book.through(author, in: scope, above: floor[author] ?? 0, acked: sequence, now: now())
            guard through > floor[author] ?? 0, let key = try? Wire.encode(LogKey(scope: scope, author: author)) else { continue }
            try? await engine.apply(.raise(key: key, to: through), to: NotedMark.kind.name)
        }
    }
}
