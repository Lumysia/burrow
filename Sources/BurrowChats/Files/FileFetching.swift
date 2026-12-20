import BurrowCore
import BurrowSync
import Foundation
import GRDB
import Synchronization

package final class FileFetchJob: FileFetch {
    package let file: FileRef
    package let progress: AsyncStream<FileProgress>
    let destination: FileLocation
    let kept: Bool
    private let continuation: AsyncStream<FileProgress>.Continuation
    private let service: FileService
    private let state: Mutex<State>

    private struct State {
        var task: Task<Void, Never>?
        var progress: FileProgress
        var paused = false
        var stopped = false
        var waiting = false
        var woken = false
        var run = 0
        var sources: [PeerDevice] = []
        var relayAllowed: Bool
        var relayed: Set<PeerDevice> = []
        var watching = false
        var feeds: [FileLocation] = []
        var notWhole: Set<FedFile> = []
    }

    init(file: FileRef, destination: FileLocation, route: FetchRoute, service: FileService, kept: Bool = false) {
        self.file = file
        self.destination = destination
        self.kept = kept
        self.service = service
        state = Mutex(State(progress: FileProgress(total: file.size, reusedLocally: 0, downloaded: 0, state: .waitingForSource), relayAllowed: route == .any))
        (progress, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    var key: FetchKey { FetchKey(file: file.id, destination: destination) }

    enum Outcome {
        case again, waiting, finished, replaced
    }

    func start() {
        state.withLock { state in
            guard state.task == nil, !state.paused, !state.stopped else { return }
            state.waiting = false
            state.woken = false
            state.run += 1
            let run = state.run
            state.task = Task { [service] in await service.run(self, run) }
        }
    }

    package func pause() async {
        let task = state.withLock { state -> Task<Void, Never>? in
            state.paused = true
            defer { state.task = nil }
            return state.task
        }
        task?.cancel()
        update { $0.state = .paused }
    }

    package func resume() async {
        state.withLock { $0.paused = false }
        start()
    }

    package func cancel() async {
        stop()
        await service.abandon(self)
        continuation.finish()
    }

    package func allowRelay() async {
        let task = state.withLock { state -> Task<Void, Never>? in
            guard !state.relayAllowed else { return nil }
            state.relayAllowed = true
            defer { state.task = nil }
            return state.task
        }
        task?.cancel()
        await task?.value
        start()
    }

    package func feed(from location: FileLocation) async {
        let task = state.withLock { state -> Task<Void, Never>? in
            if !state.feeds.contains(location) { state.feeds.append(location) }
            defer { state.task = nil }
            return state.task
        }
        task?.cancel()
        await task?.value
        start()
    }

    var feeds: [FileLocation] { state.withLock { $0.feeds } }

    func mayCheckWhole(_ file: FedFile) -> Bool {
        state.withLock { !$0.notWhole.contains(file) }
    }

    func failedWholeCheck(_ file: FedFile) {
        state.withLock { _ = $0.notWhole.insert(file) }
    }

    func mayUse(_ route: NetworkPath.Route?, of source: PeerDevice) -> Bool {
        state.withLock { state in
            guard !state.relayAllowed, case .relay = route else { return true }
            state.relayed.insert(source)
            return false
        }
    }

    func takeRelayed() -> (sources: Set<PeerDevice>, watch: Bool) {
        state.withLock { state in
            defer { state.relayed = [] }
            let watch = !state.watching && !state.relayed.isEmpty
            if watch { state.watching = true }
            return (state.relayed, watch)
        }
    }

    func watched() {
        state.withLock { $0.watching = false }
    }

    func replaced() {
        stop()
        continuation.finish()
    }

    func stop() {
        state.withLock { state in
            state.stopped = true
            state.task?.cancel()
            state.task = nil
        }
    }

    func wake() {
        let waiting = state.withLock { state in
            if state.task != nil { state.woken = true }
            return state.waiting
        }
        if waiting { start() }
    }

    func asks(_ sources: [PeerDevice]) {
        state.withLock { $0.sources = sources }
    }

    var asked: [PeerDevice] { state.withLock { $0.sources } }

    func ended(_ run: Int, waiting: Bool) -> Outcome {
        state.withLock { state in
            guard state.run == run, state.task != nil else { return .replaced }
            if waiting, state.woken {
                state.woken = false
                return .again
            }
            state.task = nil
            state.waiting = waiting
            return waiting ? .waiting : .finished
        }
    }

    func update(_ change: (inout FileProgress) -> Void) {
        let progress = state.withLock { state -> FileProgress in
            change(&state.progress)
            return state.progress
        }
        continuation.yield(progress)
        if progress.state == .done { continuation.finish() }
    }
}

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
    package nonisolated func fetch(_ file: FileRef, to destination: FileLocation, route: FetchRoute) -> any FileFetch {
        let job = FileFetchJob(file: file, destination: destination, route: route, service: self)
        Task { await self.begin(job) }
        return job
    }

    private func begin(_ job: FileFetchJob) {
        for (key, running) in fetches where key.destination == job.destination && running !== job {
            running.replaced()
            fetches[key] = nil
            if key.file != job.file.id { removePartial(of: running) }
        }
        fetches[job.key] = job
        job.start()
    }

    func abandon(_ job: FileFetchJob) {
        guard fetches[job.key] === job else { return }
        fetches[job.key] = nil
        removePartial(of: job)
    }

    func removePartial(of job: FileFetchJob) {
        if let url = try? resolve(job.destination) { try? FileManager.default.removeItem(at: Self.partial(url, for: job.file.id)) }
    }

    static func partial(_ url: URL, for file: FileID) -> URL {
        url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).\(file).partial")
    }

    enum Attempt {
        case done, waiting, behind
    }

    func run(_ job: FileFetchJob, _ run: Int) async {
        guard job.kept else { return await attempts(of: job, run) }
        guard await takeKeptTurn() else { return }
        await attempts(of: job, run)
        giveKeptTurn()
    }

    private func attempts(of job: FileFetchJob, _ run: Int) async {
        while !Task.isCancelled {
            do {
                let attempt = try await attempt(job)
                switch job.ended(run, waiting: attempt != .done) {
                case .again:
                    continue
                case .finished, .replaced:
                    return
                case .waiting:
                    let relayed = job.takeRelayed()
                    job.update { $0.state = attempt == .behind ? .running(sources: 1) : relayed.sources.isEmpty ? .waitingForSource : .waitingForDirectPath }
                    if relayed.watch { Task { await self.watch(relayed.sources, for: job) } }
                    return
                }
            } catch {
                if job.ended(run, waiting: false) != .replaced { job.update { $0.state = .failed(error) } }
                return
            }
        }
    }

    private func attempt(_ job: FileFetchJob) async throws(BurrowError) -> Attempt {
        let file = job.file.id
        if let front = downloading[file], front !== job {
            if behind[file]?.contains(where: { $0 === job }) != true { behind[file, default: []].append(job) }
            return .behind
        }
        downloading[file] = job
        defer {
            downloading[file] = nil
            for other in behind.removeValue(forKey: file) ?? [] { other.wake() }
        }
        return try await download(job) ? .waiting : .done
    }

    func wake(_ file: FileID? = nil, for source: PeerDevice) async {
        for job in fetches.values where file == nil || job.file.id == file {
            if await sources(of: job.file.id).contains(source) { job.wake() }
        }
    }

    private func sources(for job: FileFetchJob) async -> [PeerDevice] {
        let sources = await sources(of: job.file.id)
        return job.kept ? sources.filter(linked.contains) : sources
    }

    func wakeWhereSourcesChanged() async {
        for job in fetches.values where await sources(for: job) != job.asked { job.wake() }
    }

    private nonisolated func watch(_ sources: Set<PeerDevice>, for job: FileFetchJob) async {
        defer { job.watched() }
        await withTaskGroup(of: Bool.self) { group in
            for source in sources {
                group.addTask {
                    guard let link = try? await self.network.link(to: source), let channel = try? await link.open(FileFrame.channel) else { return false }
                    defer { Task { await channel.close() } }
                    for await paths in channel.paths where Self.selected(paths) == .direct { return true }
                    return false
                }
            }
            for await direct in group where direct {
                group.cancelAll()
                job.wake()
                return
            }
        }
    }

    static func selected(_ paths: [NetworkPath]) -> NetworkPath.Route? {
        paths.first(where: \.isSelected)?.route
    }

    private func download(_ job: FileFetchJob) async throws(BurrowError) -> Bool {
        let file = job.file.id
        let url = try resolve(job.destination)
        if let held = heldCopy(of: file) {
            if job.kept || held.url == url { return finished(job) }
            if held.stored, Self.copy(held.url, to: url) {
                job.update { $0.reusedLocally = job.file.size }
                return finished(job)
            }
        }
        if try takeWholeFeed(of: job, to: url) { return finished(job) }
        let sources = await sources(for: job)
        job.asks(sources)
        if job.kept, sources.isEmpty { return true }
        guard let list = try await chunkList(of: file, from: sources, job: job) else { return true }
        guard list.bytes == job.file.size else { throw .invalid }
        let spots = Self.spots(of: list, in: url)
        if Self.holds(spots) { return try finish(job, list) }
        let partial = Self.partial(url, for: file)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: partial.path) { _ = FileManager.default.createFile(atPath: partial.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: partial)
            try handle.truncate(atOffset: job.file.size)
            try handle.close()
        } catch {
            throw .storageFull
        }
        let writer = try partials(partial)
        var offsets: [Data: [UInt64]] = [:]
        var order: [Data] = []
        var sizes: [Data: Int] = [:]
        var downloaded: UInt64 = 0
        var reused: UInt64 = 0
        let parts = Self.spots(of: list, in: partial)
        let feeds = feeds(of: job)
        do {
            let written = ReadableFile(partial)
            for (hash, spot) in parts {
                if let written, written.hasData(at: spot.offset, size: spot.size), Self.verified(hash, at: spot, in: written) {
                    downloaded += UInt64(spot.size)
                } else if let data = local(hash) {
                    try writer.place(data, at: [spot.offset])
                    reused += UInt64(spot.size)
                } else if let data = Self.fed(hash, at: spot, from: feeds) {
                    try writer.place(data, at: [spot.offset])
                    downloaded += UInt64(spot.size)
                } else {
                    if offsets[hash] == nil { order.append(hash) }
                    offsets[hash, default: []].append(spot.offset)
                    sizes[hash] = spot.size
                }
            }
        }
        let prefix = HeldPrefix(parts, missing: Set(order))
        job.update { progress in
            progress.reusedLocally = reused
            progress.downloaded = downloaded
            progress.heldFromStart = prefix.value
            progress.state = .running(sources: sources.count)
        }
        let pending = Pending(order)
        let (places, expected) = (offsets, sizes)
        await pull(file, from: sources, pending: pending, job: job) { hash, data in
            guard let places = places[hash], data.count == expected[hash] else { return .refused }
            do throws(BurrowError) {
                try writer.place(data, at: places)
            } catch {
                return .failed(error)
            }
            let held = prefix.held(hash)
            job.update { progress in
                progress.downloaded += UInt64(data.count) * UInt64(places.count)
                progress.heldFromStart = held
            }
            return .kept
        }
        if let failure = pending.failure { throw failure }
        guard pending.remaining.isEmpty else { return true }
        guard Self.holds(Self.spots(of: list, in: partial)) else {
            try? FileManager.default.removeItem(at: partial)
            throw .invalid
        }
        guard rename(partial.path, url.path) == 0 else { throw .storageFull }
        return try finish(job, list)
    }

    private func finish(_ job: FileFetchJob, _ list: ChunkList) throws(BurrowError) -> Bool {
        let file = job.file.id
        let blocks = try read { db in
            Dictionary(try Row.fetchAll(db, sql: "SELECT hash, bytes FROM file_blocks WHERE file = ?", arguments: [file.bytes]).map { ($0["hash"] as Data, $0["bytes"] as Data) }, uniquingKeysWith: { first, _ in first })
        }
        if heldCopy(of: file) == nil { try register(file, size: job.file.size, chunks: list.chunks, blocks: blocks, at: job.destination, readers: .messageReaders) }
        return finished(job)
    }

    private func finished(_ job: FileFetchJob) -> Bool {
        if fetches[job.key] === job { fetches[job.key] = nil }
        job.update { $0.state = .done }
        return false
    }

    private static func copy(_ held: URL, to url: URL) -> Bool {
        (try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil
            && (try? FileManager.default.copyItem(at: held, to: url)) != nil
    }

    private static func spots(of list: ChunkList, in url: URL) -> [(hash: Data, spot: FileSpot)] {
        var offset: UInt64 = 0
        return list.chunks.map { chunk in
            defer { offset += UInt64(chunk.size) }
            return (chunk.hash, FileSpot(url: url, offset: offset, size: Int(chunk.size)))
        }
    }

    private static func holds(_ spots: [(hash: Data, spot: FileSpot)]) -> Bool {
        guard let url = spots.first?.spot.url, let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64,
              size == spots.reduce(0, { $0 + UInt64($1.spot.size) }), let file = ReadableFile(url)
        else { return false }
        return spots.allSatisfy { verified($0.hash, at: $0.spot, in: file) }
    }

    private static func verified(_ hash: Data, at spot: FileSpot, in file: ReadableFile) -> Bool {
        file.read(at: spot.offset, size: spot.size).map { Suite.one.contentDigest($0) == hash } ?? false
    }


    private func chunkList(of file: FileID, from sources: [PeerDevice], job: FileFetchJob) async throws(BurrowError) -> ChunkList? {
        var blocks = try read { db in
            Dictionary(try Row.fetchAll(db, sql: "SELECT hash, bytes FROM file_blocks WHERE file = ?", arguments: [file.bytes]).map { ($0["hash"] as Data, $0["bytes"] as Data) }, uniquingKeysWith: { first, _ in first })
        }
        var wanted = [file.bytes]
        var level: [Data] = []
        while true {
            let missing = Set(wanted.filter { blocks[$0] == nil })
            if !missing.isEmpty {
                let got = await self.blocks(missing, of: file, from: sources, job: job)
                try write { db in
                    for (hash, bytes) in got { try db.execute(sql: "INSERT OR IGNORE INTO file_blocks (hash, file, bytes) VALUES (?, ?, ?)", arguments: [hash, file.bytes, bytes]) }
                }
                guard got.count == missing.count else { return nil }
                blocks.merge(got) { first, _ in first }
            }
            let joined = level.isEmpty ? blocks[file.bytes] ?? Data() : wanted.reduce(into: Data()) { $0.append(blocks[$1] ?? Data()) }
            guard let list = Chunker.list(joined) else { throw .invalid }
            if list.level == 0 { return list }
            level = list.chunks.map(\.hash)
            wanted = level
        }
    }

    private func blocks(_ hashes: Set<Data>, of file: FileID, from sources: [PeerDevice], job: FileFetchJob) async -> [Data: Data] {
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

    private func pull(_ file: FileID, from sources: [PeerDevice], pending: Pending, job: FileFetchJob, deliver: @escaping @Sendable (Data, Data) async -> ChunkDelivery) async {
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

    private func sources(of file: FileID) async -> [PeerDevice] {
        let scopes = (try? read { db in try Data.fetchAll(db, sql: "SELECT scope FROM file_scopes WHERE file = ?", arguments: [file.bytes]) })?.compactMap { try? Wire.decode(LogScope.self, from: $0, limit: 1024) } ?? []
        var peers: [PeerDevice] = []
        for scope in [LogScope.own(me.person)] + scopes {
            for device in await membership.devices(in: scope) where device.isActive && device.peer != me && !peers.contains(device.peer) {
                peers.append(device.peer)
            }
        }
        if scopes.isEmpty { peers += linked.sorted { $0.device < $1.device }.filter { !peers.contains($0) } }
        return peers
    }
}
