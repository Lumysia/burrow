import BurrowCore
import Foundation
import GRDB

extension FileService {
    func chunkList(of file: FileRef, from sources: [PeerDevice], job: FileFetchJob) async throws(BurrowError) -> ChunkList? {
        guard let top = try await listBlocks([file.id.bytes], of: file.id, from: sources, job: job)?[file.id.bytes] else { return nil }
        guard let list = Chunker.list(top), list.level <= 1 else { throw .invalid }
        guard list.level == 1 else { return list }
        guard list.bytes <= Chunker.listingLimit(for: file.size) else { throw .invalid }
        guard let parts = try await listBlocks(Set(list.chunks.map(\.hash)), of: file.id, from: sources, job: job) else { return nil }
        var joined = Data(capacity: Int(list.bytes))
        for chunk in list.chunks {
            guard let part = parts[chunk.hash], part.count == chunk.size else { throw .invalid }
            joined.append(part)
        }
        guard let whole = Chunker.list(joined), whole.level == 0 else { throw .invalid }
        return whole
    }

    private func listBlocks(_ hashes: Set<Data>, of file: FileID, from sources: [PeerDevice], job: FileFetchJob) async throws(BurrowError) -> [Data: Data]? {
        var blocks = try storedBlocks(of: file).filter { hashes.contains($0.key) }
        let missing = hashes.subtracting(blocks.keys)
        guard !missing.isEmpty else { return blocks }
        let got = await self.blocks(missing, of: file, from: sources, job: job)
        try write { db in
            for (hash, bytes) in got { try db.execute(sql: "INSERT OR IGNORE INTO file_blocks (hash, file, bytes) VALUES (?, ?, ?)", arguments: [hash, file.bytes, bytes]) }
        }
        guard got.count == missing.count else { return nil }
        blocks.merge(got) { first, _ in first }
        return blocks
    }

    func storedBlocks(of file: FileID) throws(BurrowError) -> [Data: Data] {
        try read { db in
            Dictionary(try Row.fetchAll(db, sql: "SELECT hash, bytes FROM file_blocks WHERE file = ?", arguments: [file.bytes]).map { ($0["hash"] as Data, $0["bytes"] as Data) }, uniquingKeysWith: { first, _ in first })
        }
    }

    static func spots(of list: ChunkList, in url: URL) -> [(hash: Data, spot: FileSpot)] {
        var offset: UInt64 = 0
        return list.chunks.map { chunk in
            defer { offset += UInt64(chunk.size) }
            return (chunk.hash, FileSpot(url: url, offset: offset, size: Int(chunk.size)))
        }
    }

    static func holds(_ spots: [(hash: Data, spot: FileSpot)]) -> Bool {
        guard let url = spots.first?.spot.url, let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64,
              size == spots.reduce(0, { $0 + UInt64($1.spot.size) }), let file = ReadableFile(url)
        else { return false }
        return spots.allSatisfy { verified($0.hash, at: $0.spot, in: file) }
    }

    static func verified(_ hash: Data, at spot: FileSpot, in file: ReadableFile) -> Bool {
        file.read(at: spot.offset, size: spot.size).map { Suite.one.contentDigest($0) == hash } ?? false
    }
}
