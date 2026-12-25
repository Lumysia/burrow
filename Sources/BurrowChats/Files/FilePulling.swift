import BurrowCore
import BurrowSync
import Foundation
import GRDB
import Synchronization

final class Fetched: Sendable {
    private let state = Mutex<[Data: Data]>([:])

    func take(_ data: Data, for hash: Data) {
        state.withLock { $0[hash] = data }
    }

    var blocks: [Data: Data] { state.withLock { $0 } }
}

enum ChunkDelivery {
    case kept
    case refused
    case failed(BurrowError)
}

final class Pending: Sendable {
    enum Turn {
        case ask([Data])
        case later
        case never
    }

    private struct State {
        var queue: [Data]
        var head = 0
        var misses: [PeerDevice: Set<Data>] = [:]
        var asked = 0
        var returns: [PeerDevice: AsyncStream<Void>.Continuation] = [:]
        var failure: BurrowError?
    }

    private let state: Mutex<State>

    init(_ hashes: [Data]) {
        state = Mutex(State(queue: hashes))
    }

    func returns(for peer: PeerDevice) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        state.withLock { $0.returns[peer] = continuation }
        return stream
    }

    func next(for peer: PeerDevice) -> Turn {
        state.withLock { state in
            guard state.failure == nil else { return .never }
            let lacking = state.misses[peer] ?? []
            var batch: [Data] = []
            var skipped: [Data] = []
            while batch.count < FileFrame.batch, state.head < state.queue.count {
                let hash = state.queue[state.head]
                state.head += 1
                if lacking.contains(hash) { skipped.append(hash) } else { batch.append(hash) }
            }
            state.queue.append(contentsOf: skipped)
            if state.head > 4096, state.head * 2 > state.queue.count {
                state.queue.removeFirst(state.head)
                state.head = 0
            }
            state.asked += batch.count
            if !batch.isEmpty { return .ask(batch) }
            return state.asked > 0 ? .later : .never
        }
    }

    func delivered() {
        settle(1) { _ in }
    }

    func giveBack(_ hashes: some Collection<Data>, missingAt peer: PeerDevice) {
        settle(hashes.count) { state in
            state.queue.append(contentsOf: hashes)
            state.misses[peer, default: []].formUnion(hashes)
        }
    }

    func fail(_ error: BurrowError) {
        let waiting = state.withLock { state in
            if state.failure == nil { state.failure = error }
            return Array(state.returns.values)
        }
        for returned in waiting { returned.yield() }
    }

    var failure: BurrowError? { state.withLock { $0.failure } }

    var isDone: Bool { state.withLock { $0.asked == 0 && $0.head >= $0.queue.count } }

    private func settle(_ count: Int, _ change: (inout State) -> Void) {
        let waiting = state.withLock { state in
            let before = state.queue.count
            change(&state)
            state.asked -= count
            return state.queue.count > before || state.asked == 0 ? Array(state.returns.values) : []
        }
        for returned in waiting { returned.yield() }
    }

    var remaining: [Data] { state.withLock { Array($0.queue[$0.head...]) } }
}

extension FileService {
    func blocks(_ hashes: Set<Data>, of file: FileID, from sources: [PeerDevice], job: FileFetchJob) async -> [Data: Data] {
        let fetched = Fetched()
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                group.addTask {
                    await self.pull(file, from: source, pending: Pending(Array(hashes)), job: job) { hash, data in
                        fetched.take(data, for: hash)
                        return .kept
                    }
                }
            }
            for await _ in group where fetched.blocks.count == hashes.count { group.cancelAll() }
        }
        return fetched.blocks
    }

    func pull(_ file: FileID, from sources: [PeerDevice], pending: Pending, job: FileFetchJob, deliver: @escaping @Sendable (Data, Data) async -> ChunkDelivery) async {
        var left = pending.remaining.count
        while left > 0, pending.failure == nil {
            await withTaskGroup(of: Void.self) { group in
                for source in sources {
                    group.addTask { await self.pull(file, from: source, pending: pending, job: job, deliver: deliver) }
                }
                for await _ in group where pending.isDone { group.cancelAll() }
            }
            let now = pending.remaining.count
            guard now < left else { return }
            left = now
        }
    }

    private nonisolated func pull(_ file: FileID, from source: PeerDevice, pending: Pending, job: FileFetchJob, deliver: @escaping @Sendable (Data, Data) async -> ChunkDelivery) async {
        guard let link = try? await network.link(to: source), let channel = try? await link.open(FileFrame.channel) else { return }
        defer { Task { await channel.close() } }
        let route = Mutex<NetworkPath.Route?>(nil)
        let (known, learned) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let following = Task {
            for await paths in channel.paths {
                route.withLock { $0 = Self.selected(paths) }
                learned.yield()
            }
            learned.finish()
        }
        defer { following.cancel() }
        for await _ in known { break }
        var returned = pending.returns(for: source).makeAsyncIterator()
        var frames = channel.messages.makeAsyncIterator()
        var open = Set<Data>()
        do {
            while pending.failure == nil {
                var turn = Pending.Turn.never
                while open.count <= FileFrame.batch * (FileFrame.window - 1), job.mayUse(route.withLock { $0 }, of: source) {
                    turn = pending.next(for: source)
                    guard case .ask(let batch) = turn else { break }
                    open.formUnion(batch)
                    try await channel.send(try Wire.encode(FileFrame.want(file: file, hashes: batch)))
                }
                if open.isEmpty {
                    guard case .later = turn, await returned.next() != nil else { return }
                    continue
                }
                guard let bytes = try await frames.next(), let frame = try? Wire.decode(FileFrame.self, from: bytes, limit: FileFrame.maximumBytes) else { break }
                switch frame {
                case .chunk(let hash, let data):
                    guard open.remove(hash) != nil else { continue }
                    guard Suite.one.contentDigest(data) == hash else {
                        pending.giveBack([hash], missingAt: source)
                        continue
                    }
                    switch await deliver(hash, data) {
                    case .kept: pending.delivered()
                    case .refused: pending.giveBack([hash], missingAt: source)
                    case .failed(let error): pending.fail(error)
                    }
                case .missing(let hashes):
                    let lacking = open.intersection(hashes)
                    open.subtract(lacking)
                    pending.giveBack(lacking, missingAt: source)
                case .want, .have:
                    break
                }
            }
        } catch {}
        if !open.isEmpty { pending.giveBack(open, missingAt: source) }
    }

    func sources(of file: FileID) async -> [PeerDevice] {
        let scopes = (try? read { db in try Data.fetchAll(db, sql: "SELECT scope FROM file_scopes WHERE file = ?", arguments: [file.bytes]) })?.compactMap { try? Wire.decode(LogScope.self, from: $0, limit: 1024) } ?? []
        var peers: [PeerDevice] = []
        for scope in [LogScope.own(me.person)] + scopes + scopesPicturing(file) {
            for device in await membership.devices(in: scope) where device.isActive && device.peer != me && !peers.contains(device.peer) {
                peers.append(device.peer)
            }
        }
        if scopes.isEmpty { peers += linked.sorted { $0.device < $1.device }.filter { !peers.contains($0) } }
        return peers
    }
}
