import BurrowCore
import Foundation
import Synchronization

extension FileService {
    static func fed(_ hash: Data, at spot: FileSpot, from feeds: [ReadableFile]) -> Data? {
        for feed in feeds where feed.hasData(at: spot.offset, size: spot.size) {
            if let data = feed.read(at: spot.offset, upTo: spot.size), data.count == spot.size, Suite.one.contentDigest(data) == hash {
                return data
            }
        }
        return nil
    }

    func feeds(of job: FileFetchJob) -> [ReadableFile] {
        job.feeds.compactMap { try? resolve($0) }.compactMap(ReadableFile.init)
    }

    func takeWholeFeed(of job: FileFetchJob, to url: URL) throws(BurrowError) -> Bool {
        for location in job.feeds {
            guard let feed = try? resolve(location),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: feed.path),
                  attributes[.size] as? UInt64 == job.file.size,
                  ReadableFile(feed)?.hasNoHole(below: job.file.size) == true
            else { continue }
            let stamp = FedFile(location: location, modified: attributes[.modificationDate] as? Date)
            guard job.mayCheckWhole(stamp), let chunks = try? Chunker.chunks(of: feed) else { continue }
            let (root, blocks) = Chunker.blocks(for: chunks)
            guard root == job.file.id.bytes else {
                job.failedWholeCheck(stamp)
                continue
            }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: url.path) { try FileManager.default.copyItem(at: feed, to: url) }
            } catch {
                throw .storageFull
            }
            try register(job.file.id, size: job.file.size, chunks: chunks, blocks: blocks, at: job.destination, readers: .messageReaders)
            job.update { progress in
                progress.downloaded = job.file.size
                progress.heldFromStart = job.file.size
            }
            return true
        }
        return false
    }
}

struct FedFile: Hashable, Sendable {
    let location: FileLocation
    let modified: Date?
}

final class HeldPrefix: Sendable {
    private struct State {
        var ends: [(hash: Data, end: UInt64)]
        var missing: Set<Data>
        var next = 0
    }

    private let state: Mutex<State>

    init(_ spots: [(hash: Data, spot: FileSpot)], missing: Set<Data>) {
        state = Mutex(State(ends: spots.map { ($0.hash, $0.spot.offset + UInt64($0.spot.size)) }, missing: missing))
    }

    func held(_ hash: Data) -> UInt64 {
        state.withLock { state in
            state.missing.remove(hash)
            return Self.advance(&state)
        }
    }

    var value: UInt64 {
        state.withLock { Self.advance(&$0) }
    }

    private static func advance(_ state: inout State) -> UInt64 {
        while state.next < state.ends.count, !state.missing.contains(state.ends[state.next].hash) {
            state.next += 1
        }
        return state.next == 0 ? 0 : state.ends[state.next - 1].end
    }
}
