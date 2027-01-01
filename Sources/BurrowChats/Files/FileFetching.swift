import BurrowCore
import BurrowSync
import Foundation
import GRDB

extension FileService {
    package nonisolated func fetch(_ file: FileRef, to destination: FileLocation, route: FetchRoute) -> any FileFetch {
        let job = FileFetchJob(file: file, destination: destination, route: route, service: self)
        if case .terminated = asking.yield(job) { job.replaced() }
        return job
    }

    func begin(_ job: FileFetchJob) {
        guard !isClosed else { return job.replaced() }
        for (key, running) in fetches where key.destination == job.destination && running !== job {
            running.replaced()
            fetches[key] = nil
            if key.file != job.file.id { removePartial(of: running) }
        }
        guard !job.isStopped else { return removePartial(of: job) }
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

    static let lookedAtOnce = 32 * 1024 * 1024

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
            if await sources(of: job.file.id).contains(source) { job.linked(source) }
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
        guard let list = try await chunkList(of: job.file, from: sources, job: job) else { return true }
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
            var unseen = 0
            for (hash, spot) in parts {
                unseen += spot.size
                if unseen >= Self.lookedAtOnce {
                    unseen = 0
                    job.found(reused: reused, downloaded: downloaded, sources: sources.count)
                    await Task.yield()
                    if Task.isCancelled { return true }
                }
                if let written, written.hasData(at: spot.offset, size: spot.size), Self.verified(hash, at: spot, in: written) {
                    if job.hasReused(hash) { reused += UInt64(spot.size) } else { downloaded += UInt64(spot.size) }
                } else if let data = local(hash), data.count == spot.size {
                    try writer.place(data, at: [spot.offset])
                    job.reused(hash)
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
        let blocks = try storedBlocks(of: file)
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
}
