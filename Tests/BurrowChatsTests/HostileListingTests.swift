import BurrowCore
@testable import BurrowChats
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct HostileListingTests {
    let world = chatsWorld()
    let part = ChunkInfo(hash: Data(repeating: 7, count: 32), size: UInt32(Chunker.maximum))

    func fetching(_ list: ChunkList, size: UInt64) async throws -> FileProgress? {
        let ana = try await world.person(named: "Ana")
        let mal = try await world.person(named: "Mal")
        try await world.befriend(ana, mal)
        let bytes = try Wire.encode(list)
        let root = Suite.one.contentDigest(bytes)
        let file = FileRef(id: try FileID(bytes: root), size: size)
        try await mal.fileService.register(file.id, size: size, chunks: [], blocks: [root: bytes], at: FileLocation(root: "app", path: "bait"), readers: .messageReaders)
        let fetch = ana.files.fetch(file, to: FileLocation(root: "app", path: "caught"))
        _ = try await eventually { if case .failed = await latest(fetch)?.state { true } else { false } }
        return await latest(fetch)
    }

    func isRefused(_ list: ChunkList, size: UInt64) async throws -> Bool {
        if case .failed(.invalid) = try await fetching(list, size: size)?.state { true } else { false }
    }

    @Test func aListThatRepeatsOnePartIsRefusedBeforeThePartIsFetched() async throws {
        #expect(try await isRefused(ChunkList(level: 1, chunks: Array(repeating: part, count: 5000)), size: 1 << 20))
    }

    @Test func aListOfListsOfListsIsRefused() async throws {
        #expect(try await isRefused(ChunkList(level: 2, chunks: [ChunkInfo(hash: part.hash, size: 1000)]), size: 1 << 40))
    }

    @Test func aListWithAnImpossibleChunkIsRefused() throws {
        for chunk in [ChunkInfo(hash: part.hash, size: 0), ChunkInfo(hash: part.hash, size: part.size + 1), ChunkInfo(hash: Data(count: 31), size: 1)] {
            #expect(Chunker.list(try Wire.encode(ChunkList(level: 0, chunks: [chunk]))) == nil)
        }
        #expect(Chunker.list(try Wire.encode(ChunkList(level: 0, chunks: [part]))) != nil)
    }

    @Test(arguments: [1, 5_000, 1 << 20])
    func theListOfTheBiggestFileOfAnySizeFits(count: Int) throws {
        let smallest = ChunkInfo(hash: part.hash, size: UInt32(Chunker.minimum))
        let bytes = try Wire.encode(ChunkList(level: 0, chunks: Array(repeating: smallest, count: count)))
        #expect(bytes.count <= Chunker.listingLimit(for: UInt64(count * Chunker.minimum)))
        #expect(Chunker.list(bytes)?.chunks.count == count)
    }
}
