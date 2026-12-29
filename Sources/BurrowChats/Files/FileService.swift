import BurrowCore
import BurrowSync
import Foundation
import GRDB

package enum FileFrame: Hashable, Sendable, Codable {
    case want(file: FileID, hashes: [Data])
    case chunk(hash: Data, bytes: Data)
    case missing(hashes: [Data])
    case have(file: FileID)

    package static let channel: ChannelName = "files"
    static let maximumBytes = Chunker.maximum + 1024
    static let batch = 8
    static let window = 8
    static let asksKept = 4096
}

package final class FileScopes: Sendable {
    let changes: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation

    package init() {
        (changes, changed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func pictureScopesChanged() {
        changed.yield()
    }

    func offer(_ attachment: Attachment, in scope: LogScope, at time: HybridTime, listedIn list: FileList, _ db: Database) throws {
        var files = [(attachment.file, attachment.mediaType, false)]
        if let original = attachment.original { files.append((original.file, original.mediaType, true)) }
        var new = false
        for (file, media, isOriginal) in files {
            try db.execute(sql: "INSERT OR IGNORE INTO file_scopes (file, scope) VALUES (?, ?)", arguments: [file.id.bytes, scope.key])
            new = new || db.changesCount > 0
            try db.execute(sql: "INSERT OR IGNORE INTO \(list.rawValue) (file, scope, size, media, time, original) VALUES (?, ?, ?, ?, ?, ?)", arguments: [
                file.id.bytes, scope.key, Int64(clamping: file.size), media, Int64(clamping: time.milliseconds), isOriginal,
            ])
            new = new || db.changesCount > 0
        }
        if new { db.afterNextTransaction { [changed] _ in changed.yield() } }
    }
}

enum FileList: String, CaseIterable {
    case chats = "chat_files"
    case moments = "moment_files"

    var statements: [String] {
        [
            "CREATE TABLE \(rawValue) (file BLOB NOT NULL, scope BLOB NOT NULL, size INTEGER NOT NULL, media TEXT NOT NULL, time INTEGER NOT NULL, original INTEGER NOT NULL, PRIMARY KEY (file, scope)) WITHOUT ROWID",
            "CREATE INDEX \(rawValue)_time ON \(rawValue) (original, time DESC)",
        ]
    }
}

struct FileSpot: Sendable {
    let url: URL
    let offset: UInt64
    let size: Int
}

package actor FileService {
    package static let schema = Schema(owner: "files", statements: [
        "CREATE TABLE file_entries (file BLOB PRIMARY KEY NOT NULL, size INTEGER NOT NULL, readers INTEGER NOT NULL, root TEXT NOT NULL, path TEXT NOT NULL, stored INTEGER NOT NULL, offered INTEGER NOT NULL, modified REAL NOT NULL, added INTEGER NOT NULL) WITHOUT ROWID",
        "CREATE TABLE file_chunks (hash BLOB NOT NULL, file BLOB NOT NULL, offset INTEGER NOT NULL, size INTEGER NOT NULL, PRIMARY KEY (hash, file, offset)) WITHOUT ROWID",
        "CREATE INDEX file_chunks_file ON file_chunks (file, offset)",
        "CREATE TABLE file_blocks (hash BLOB NOT NULL, file BLOB NOT NULL, bytes BLOB NOT NULL, PRIMARY KEY (hash, file)) WITHOUT ROWID",
        "CREATE TABLE file_scopes (file BLOB NOT NULL, scope BLOB NOT NULL, PRIMARY KEY (file, scope)) WITHOUT ROWID",
        "CREATE TABLE file_settings (name TEXT PRIMARY KEY NOT NULL, value INTEGER NOT NULL) WITHOUT ROWID",
    ])
    static let storedRoot = ""

    let me: PeerDevice
    let store: Store
    let membership: any Membership
    let network: any Network
    let roots: [String: URL]
    let storage: URL
    let now: @Sendable () -> UInt64
    let partials: @Sendable (URL) throws(BurrowError) -> any PartialWriting
    var fetches: [FetchKey: FileFetchJob] = [:]
    private var links: [PeerDevice: any Link] = [:]
    private var asked: [PeerDevice: [FileID]] = [:]
    private var watchers: [Task<Void, Never>] = []
    private(set) var isClosed = false
    var keeping: AttachmentKeeping?
    var keptAtWork = 0
    var keptTurns: [CheckedContinuation<Bool, Never>] = []
    var downloading: [FileID: FileFetchJob] = [:]
    var behind: [FileID: [FileFetchJob]] = [:]
    package nonisolated let scopes = FileScopes()
    private var pictures: [LogScope: Set<FileID>] = [:]
    nonisolated let asking: AsyncStream<FileFetchJob>.Continuation
    private let askedFetches: AsyncStream<FileFetchJob>

    var linked: Set<PeerDevice> { Set(links.keys) }

    package init(me: PeerDevice, store: Store, membership: any Membership, network: any Network, roots: [String: URL], storage: URL, now: @escaping @Sendable () -> UInt64,
                 partials: @escaping @Sendable (URL) throws(BurrowError) -> any PartialWriting = { url throws(BurrowError) in try PartialFile(url) }) {
        self.me = me
        self.store = store
        self.membership = membership
        self.network = network
        self.roots = roots
        self.storage = storage
        self.now = now
        self.partials = partials
        (askedFetches, asking) = AsyncStream.makeStream()
    }

    package func start(membershipChanges: AsyncStream<Void>) {
        guard watchers.isEmpty else { return }
        let links = network.links
        let scopeChanges = scopes.changes
        let askedFetches = askedFetches
        Task { [weak self] in
            for await job in askedFetches { await self?.begin(job) }
        }
        watchers = [
            Task { [weak self] in
                for await link in links { await self?.adopt(link) }
            },
            Task { [weak self] in
                for await _ in membershipChanges { await self?.readersOrSourcesChanged() }
            },
            Task { [weak self] in
                for await _ in scopeChanges {
                    await self?.readersOrSourcesChanged()
                    await self?.keepUp()
                }
            },
        ]
    }

    package func close() {
        isClosed = true
        asking.finish()
        for watcher in watchers { watcher.cancel() }
        watchers = []
        for job in fetches.values { job.replaced() }
        fetches = [:]
        links = [:]
        asked = [:]
        releaseKeptTurns()
    }

    private func adopt(_ link: any Link) async {
        let channels = link.incoming
        links[link.peer] = link
        Task { [weak self] in
            for await channel in channels where channel.name == FileFrame.channel {
                Task { await self?.serve(channel) }
            }
            await self?.unlink(link)
        }
        await wake(for: link.peer)
    }

    private func unlink(_ link: any Link) {
        guard let current = links[link.peer], current as AnyObject === link as AnyObject else { return }
        links[link.peer] = nil
        asked[link.peer] = nil
    }

    private func readersOrSourcesChanged() async {
        await answerAsked()
        await wakeWhereSourcesChanged()
    }

    private func noteAsked(_ file: FileID, by peer: PeerDevice) {
        guard links[peer] != nil, asked[peer]?.contains(file) != true else { return }
        asked[peer, default: []].append(file)
        if let count = asked[peer]?.count, count > FileFrame.asksKept { asked[peer]?.removeFirst(count - FileFrame.asksKept) }
    }

    private func answerAsked(_ file: FileID? = nil) async {
        for (peer, files) in asked {
            for wanted in files where file == nil || wanted == file {
                guard await mayServe(wanted, to: peer), serving(wanted) != nil, let link = links[peer], let index = asked[peer]?.firstIndex(of: wanted) else { continue }
                asked[peer]?.remove(at: index)
                Task {
                    guard let channel = try? await link.open(FileFrame.channel) else { return }
                    try? await channel.send(Wire.encode(FileFrame.have(file: wanted)))
                    await channel.close()
                }
            }
        }
    }

    private func offered(_ file: FileID) {
        guard asked.values.contains(where: { $0.contains(file) }) else { return }
        Task { await answerAsked(file) }
    }

    func read<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        try store.reading(body)
    }

    func write<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        try store.writing(body)
    }

    func resolve(_ location: FileLocation) throws(BurrowError) -> URL {
        let base = location.root == Self.storedRoot ? storage : roots[location.root]
        guard let base, !location.path.isEmpty, !location.path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { throw .notFound }
        return base.appending(path: location.path)
    }

    package func offer(pictures files: Set<FileID>, in scope: LogScope) {
        guard pictures[scope, default: []] != files else { return }
        pictures[scope] = files.isEmpty ? nil : files
        scopes.pictureScopesChanged()
    }

    func scopesPicturing(_ file: FileID) -> [LogScope] {
        pictures.filter { $0.value.contains(file) }.keys.sorted { $0.key.lexicographicallyPrecedes($1.key) }
    }

    package func add(_ source: FileSource, readers: FileReaders) throws(BurrowError) -> FileRef {
        let url: URL
        switch source {
        case .copy(let copied): url = copied
        case .inPlace(let location):
            url = try resolve(location)
            if let known = try unchanged(at: location, url: url) {
                try write { db in
                    try db.execute(sql: "UPDATE file_entries SET readers = max(readers, ?), offered = 1 WHERE file = ?", arguments: [readers == .messageReaders ? 1 : 0, known.id.bytes])
                }
                offered(known.id)
                return known
            }
        }
        let chunks = try Chunker.chunks(of: url)
        guard chunks.count <= Chunker.maximumChunks else { throw .tooLarge(limit: Chunker.maximumChunks) }
        let (root, blocks) = Chunker.blocks(for: chunks)
        guard let file = try? FileID(bytes: root) else { throw .invalid }
        let size = chunks.reduce(UInt64(0)) { $0 + UInt64($1.size) }
        let location: FileLocation
        switch source {
        case .copy(let copied):
            location = FileLocation(root: Self.storedRoot, path: "files/\(file)")
            let target = try resolve(location)
            if !FileManager.default.fileExists(atPath: target.path) {
                let partial = target.appendingPathExtension("partial")
                do {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? FileManager.default.removeItem(at: partial)
                    try FileManager.default.copyItem(at: copied, to: partial)
                    try FileManager.default.moveItem(at: partial, to: target)
                } catch {
                    throw .storageFull
                }
            }
        case .inPlace(let inPlace):
            location = inPlace
        }
        try register(file, size: size, chunks: chunks, blocks: blocks, at: location, readers: readers)
        try enforceStorageLimit()
        return FileRef(id: file, size: size)
    }

    private func unchanged(at location: FileLocation, url: URL) throws(BurrowError) -> FileRef? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970,
              let row = try read({ db in
                  try Row.fetchOne(db, sql: "SELECT file, size, modified FROM file_entries WHERE root = ? AND path = ? ORDER BY added DESC", arguments: [location.root, location.path])
              }),
              row["size"] as Int64 == size, abs(row["modified"] as Double - modified) < 0.001,
              let file = try? FileID(bytes: row["file"]) else { return nil }
        return FileRef(id: file, size: UInt64(size))
    }

    func register(_ file: FileID, size: UInt64, chunks: [ChunkInfo], blocks: [Data: Data], at location: FileLocation, readers: FileReaders) throws(BurrowError) {
        let modified = Self.modified(try resolve(location)) ?? 0
        try write { db in
            let wider = readers == .messageReaders ? 1 : 0
            try db.execute(sql: """
                INSERT INTO file_entries (file, size, readers, root, path, stored, offered, modified, added) VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?)
                ON CONFLICT DO UPDATE SET readers = max(readers, excluded.readers), root = excluded.root, path = excluded.path, stored = excluded.stored, offered = 1, modified = excluded.modified
                """, arguments: [file.bytes, Int64(clamping: size), wider, location.root, location.path, location.root == Self.storedRoot, modified, Int64(clamping: now())])
            try db.execute(sql: "DELETE FROM file_chunks WHERE file = ?", arguments: [file.bytes])
            var offset: Int64 = 0
            for chunk in chunks {
                try db.execute(sql: "INSERT OR IGNORE INTO file_chunks (hash, file, offset, size) VALUES (?, ?, ?, ?)", arguments: [chunk.hash, file.bytes, offset, Int64(chunk.size)])
                offset += Int64(chunk.size)
            }
            for (hash, bytes) in blocks {
                try db.execute(sql: "INSERT OR IGNORE INTO file_blocks (hash, file, bytes) VALUES (?, ?, ?)", arguments: [hash, file.bytes, bytes])
            }
        }
        offered(file)
    }

    static func modified(_ url: URL) -> Double? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?.timeIntervalSince1970
    }

    package func moved(_ file: FileRef, to location: FileLocation) -> Bool {
        guard location.root != Self.storedRoot, let url = try? resolve(location), let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.size] as? NSNumber)?.uint64Value == file.size, let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 else { return false }
        let isKnown = try? write { db in
            try db.execute(sql: "UPDATE file_entries SET root = ?, path = ?, offered = 1 WHERE file = ? AND size = ? AND modified = ? AND stored = 0", arguments: [
                location.root, location.path, file.id.bytes, Int64(clamping: file.size), modified,
            ])
            return db.changesCount > 0
        }
        guard isKnown == true else { return false }
        offered(file.id)
        return true
    }

    package func stopOffering(_ file: FileRef) {
        guard let entry = try? read({ db in try Row.fetchOne(db, sql: "SELECT root, path, stored FROM file_entries WHERE file = ?", arguments: [file.id.bytes]) }) else { return }
        if entry["stored"] as Bool, let url = try? resolve(FileLocation(root: entry["root"], path: entry["path"])) { try? FileManager.default.removeItem(at: url) }
        try? write { db in
            try db.execute(sql: "DELETE FROM file_entries WHERE file = ?", arguments: [file.id.bytes])
            try db.execute(sql: "DELETE FROM file_chunks WHERE file = ?", arguments: [file.id.bytes])
            try db.execute(sql: "DELETE FROM file_blocks WHERE file = ?", arguments: [file.id.bytes])
        }
    }

    package func setStorageLimit(_ bytes: UInt64?) throws(BurrowError) {
        try write { db in
            if let bytes {
                try db.execute(sql: "INSERT INTO file_settings (name, value) VALUES ('storage limit', ?) ON CONFLICT DO UPDATE SET value = excluded.value", arguments: [Int64(clamping: bytes)])
            } else {
                try db.execute(sql: "DELETE FROM file_settings WHERE name = 'storage limit'")
            }
        }
        try enforceStorageLimit()
    }

    private func enforceStorageLimit() throws(BurrowError) {
        let (limit, stored) = try read { db in
            (try Int64.fetchOne(db, sql: "SELECT value FROM file_settings WHERE name = 'storage limit'"),
             try Row.fetchAll(db, sql: "SELECT file, size FROM file_entries WHERE stored = 1 ORDER BY added"))
        }
        guard let limit else { return }
        var total = stored.reduce(Int64(0)) { $0 + ($1["size"] as Int64) }
        for row in stored where total > limit {
            guard let file = try? FileID(bytes: row["file"]) else { continue }
            stopOffering(FileRef(id: file, size: UInt64(row["size"] as Int64)))
            total -= row["size"] as Int64
        }
    }

    func mayServe(_ file: FileID, to peer: PeerDevice) async -> Bool {
        if peer.person == me.person { return true }
        guard let (readers, scopes) = try? read({ db in
            (try Int.fetchOne(db, sql: "SELECT readers FROM file_entries WHERE file = ?", arguments: [file.bytes]),
             try Data.fetchAll(db, sql: "SELECT scope FROM file_scopes WHERE file = ?", arguments: [file.bytes]))
        }), readers != 0 else { return false }
        let shared = Set(await membership.scopes(sharedWith: peer.person).map(\.key))
        if scopesPicturing(file).contains(where: { shared.contains($0.key) }) { return true }
        if scopes.isEmpty { return shared.contains(LogScope(.pair(peer.person), me: me.person).key) }
        return scopes.contains(where: shared.contains)
    }

    func bytes(of hash: Data, in file: FileID, from served: ReadableFile?) -> Data? {
        guard let spot = try? read({ db in try Row.fetchOne(db, sql: "SELECT offset, size FROM file_chunks WHERE hash = ? AND file = ? LIMIT 1", arguments: [hash, file.bytes]) }) else {
            return try? read { db in try Data.fetchOne(db, sql: "SELECT bytes FROM file_blocks WHERE hash = ? AND file = ?", arguments: [hash, file.bytes]) }
        }
        if let data = served?.read(at: UInt64(spot["offset"] as Int64), size: Int(spot["size"] as Int64)), Suite.one.contentDigest(data) == hash { return data }
        return local(hash)
    }

    func heldCopy(of file: FileID) -> (url: URL, stored: Bool)? {
        guard let entry = try? read({ db in try Row.fetchOne(db, sql: "SELECT root, path, modified, stored FROM file_entries WHERE file = ? AND offered = 1", arguments: [file.bytes]) }),
              let url = try? resolve(FileLocation(root: entry["root"], path: entry["path"])),
              Self.modified(url) == entry["modified"] else { return nil }
        return (url, entry["stored"])
    }

    func serving(_ file: FileID) -> ReadableFile? {
        heldCopy(of: file).flatMap { ReadableFile($0.url) }
    }

    func local(_ hash: Data) -> Data? {
        let rows = (try? read { db in
            try Row.fetchAll(db, sql: "SELECT e.file, e.root, e.path, e.modified, c.offset, c.size FROM file_chunks c JOIN file_entries e ON e.file = c.file WHERE c.hash = ? AND e.offered = 1", arguments: [hash])
        }) ?? []
        for row in rows {
            guard let url = try? resolve(FileLocation(root: row["root"], path: row["path"])) else { continue }
            let spot = FileSpot(url: url, offset: UInt64(row["offset"] as Int64), size: Int(row["size"] as Int64))
            if Self.modified(url) == row["modified"], let data = Self.read(spot), Suite.one.contentDigest(data) == hash { return data }
            let file: Data = row["file"]
            try? write { db in try db.execute(sql: "UPDATE file_entries SET offered = 0 WHERE file = ?", arguments: [file]) }
        }
        return nil
    }

    static func read(_ spot: FileSpot) -> Data? {
        ReadableFile(spot.url)?.read(at: spot.offset, size: spot.size)
    }

    private func serve(_ channel: any LinkChannel) async {
        defer { Task { await channel.close() } }
        await channel.setPriority(.background)
        do {
            for try await frame in channel.messages {
                switch try? Wire.decode(FileFrame.self, from: frame, limit: FileFrame.maximumBytes) {
                case .want(let file, let hashes):
                    guard hashes.count <= FileFrame.batch else { return }
                    let allowed = await mayServe(file, to: channel.peer)
                    let served = allowed ? serving(file) : nil
                    var missing: [Data] = []
                    for hash in hashes {
                        if allowed, let data = bytes(of: hash, in: file, from: served) {
                            try await channel.send(try Wire.encode(FileFrame.chunk(hash: hash, bytes: data)))
                        } else {
                            missing.append(hash)
                        }
                    }
                    guard !missing.isEmpty else { continue }
                    if served == nil { noteAsked(file, by: channel.peer) }
                    try await channel.send(try Wire.encode(FileFrame.missing(hashes: missing)))
                    if served == nil { await answerAsked(file) }
                case .have(let file):
                    await wake(file, for: channel.peer)
                case .chunk, .missing, nil:
                    return
                }
            }
        } catch {}
    }
}

struct FetchKey: Hashable {
    let file: FileID
    let destination: FileLocation
}
