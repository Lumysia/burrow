import BurrowCore
import BurrowSync
import Foundation
import GRDB

extension FileService {
    static let keptFolder = "kept"
    static let keptAtOnce = 4

    static func keptLocation(of file: FileID) -> FileLocation {
        FileLocation(root: storedRoot, path: "\(keptFolder)/\(file)")
    }

    static func isKept(root: String, path: String) -> Bool {
        root == storedRoot && path.hasPrefix("\(keptFolder)/")
    }

    package func keepAttachments(_ keeping: AttachmentKeeping?) {
        self.keeping = keeping
        if keeping == nil { keep([]) } else { keepUp() }
    }

    func keepUp() {
        if let keeping, let wanted = try? wantedFiles(keeping) { keep(wanted) }
    }

    private func keep(_ wanted: [FileRef]) {
        guard !isClosed else { return }
        let ids = Set(wanted.map(\.id))
        for (key, job) in fetches where job.kept && !ids.contains(key.file) {
            job.replaced()
            fetches[key] = nil
            removePartial(of: job)
        }
        for file in keptFiles() where !ids.contains(file.id) { stopOffering(file) }
        if !wanted.isEmpty { prepareKeptFolder() }
        for file in wanted where heldCopy(of: file.id) == nil {
            let job = FileFetchJob(file: file, destination: Self.keptLocation(of: file.id), route: .any, service: self, kept: true)
            guard fetches[job.key] == nil else { continue }
            fetches[job.key] = job
            job.start()
        }
    }

    private func prepareKeptFolder() {
        guard var folder = try? resolve(FileLocation(root: Self.storedRoot, path: Self.keptFolder)) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if canImport(Darwin)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        #endif
    }

    private func keptFiles() -> [FileRef] {
        let rows = (try? read { db in try Row.fetchAll(db, sql: "SELECT file, size FROM file_entries WHERE root = ? AND path LIKE ?", arguments: [Self.storedRoot, "\(Self.keptFolder)/%"]) }) ?? []
        return rows.compactMap { row in (try? FileID(bytes: row["file"])).map { FileRef(id: $0, size: UInt64(row["size"] as Int64)) } }
    }

    private func wantedFiles(_ keeping: AttachmentKeeping) throws(BurrowError) -> [FileRef] {
        let lists = FileList.allCases.map { "SELECT file, size, media, time, original FROM \($0.rawValue) WHERE size <= ?1" }.joined(separator: " UNION ALL ")
        return try read { db in
            var wanted: [FileRef] = []
            var seen: Set<Data> = []
            var space: UInt64 = 0
            let rows = try Row.fetchCursor(db, sql: "\(lists) ORDER BY original, time DESC, file", arguments: [Int64(clamping: keeping.largestFile)])
            while let row = try rows.next() {
                let size = UInt64(row["size"] as Int64)
                guard keeping.covers(mediaType: row["media"], size: size), seen.insert(row["file"]).inserted, let file = try? FileID(bytes: row["file"]) else { continue }
                if try heldElsewhere(file, db) { continue }
                space += size
                guard space <= keeping.space else { break }
                wanted.append(FileRef(id: file, size: size))
            }
            return wanted
        }
    }

    private func heldElsewhere(_ file: FileID, _ db: Database) throws -> Bool {
        guard let entry = try Row.fetchOne(db, sql: "SELECT root, path, modified FROM file_entries WHERE file = ? AND offered = 1", arguments: [file.bytes]),
              !Self.isKept(root: entry["root"], path: entry["path"]),
              let url = try? resolve(FileLocation(root: entry["root"], path: entry["path"]))
        else { return false }
        return Self.modified(url) == entry["modified"]
    }

    func takeKeptTurn() async -> Bool {
        guard keptAtWork >= Self.keptAtOnce else {
            keptAtWork += 1
            return true
        }
        return await withCheckedContinuation { keptTurns.append($0) }
    }

    func giveKeptTurn() {
        if keptTurns.isEmpty { keptAtWork = max(0, keptAtWork - 1) } else { keptTurns.removeFirst().resume(returning: true) }
    }

    func releaseKeptTurns() {
        for turn in keptTurns { turn.resume(returning: false) }
        keptTurns = []
        keptAtWork = 0
    }
}
