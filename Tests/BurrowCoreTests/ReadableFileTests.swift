import Foundation
import Testing
@testable import BurrowCore
#if canImport(Darwin)
import Darwin
#endif

struct ReadableFileTests {
    static func scratch(_ name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "burrow-readable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: name)
    }

    static func sparse(_ url: URL, bytes: UInt64) throws {
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: bytes)
        try handle.close()
    }

    #if canImport(Darwin)
    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
    #endif

    @Test func aReadReturnsExactlyTheBytesAskedForOrNothing() throws {
        let url = try Self.scratch("blob")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let bytes = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try bytes.write(to: url)
        let file = try #require(ReadableFile(url))
        #expect(file.read(at: 100, size: 50) == bytes[100..<150])
        #expect(file.read(at: 9_990, size: 10) == bytes[9_990..<10_000])
        #expect(file.read(at: 9_990, size: 11) == nil)
        #expect(file.read(at: 9_990, upTo: 100) == bytes[9_990..<10_000])
        #expect(file.read(at: 10_000, upTo: 100) == Data())
        #expect(file.read(at: 20_000, size: 1) == nil)
        #expect(ReadableFile(url.appendingPathExtension("missing")) == nil)
    }

    @Test func aFileOfAnyLengthChunksTheSameAsItsBytes() throws {
        let url = try Self.scratch("noise")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var state: UInt64 = 7
        let bytes = Data((0..<(9 << 20) + 12_345).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 33)
        })
        try bytes.write(to: url)
        #expect(try Chunker.chunks(of: url) == Chunker.chunks(of: bytes))
        #expect(throws: BurrowError.notFound) { try Chunker.chunks(of: url.appendingPathExtension("missing")) }
    }

    @Test func anExtendedFileHasNoDataUntilSomethingIsWritten() throws {
        let url = try Self.scratch("extended")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let size: UInt64 = 8 << 20
        try Self.sparse(url, bytes: size)
        let file = try #require(ReadableFile(url))
        #expect(!file.hasData(at: 0, size: Int(size)))
        let writer = try FileHandle(forWritingTo: url)
        try writer.seek(toOffset: 4 << 20)
        try writer.write(contentsOf: Data(repeating: 9, count: 100_000))
        try writer.close()
        #expect(file.hasData(at: (4 << 20) - 1_000, size: 200_000))
        #expect(file.hasData(at: (4 << 20) + 50_000, size: 10))
        #expect(!file.hasData(at: size, size: 10))
    }

    #if canImport(Darwin)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BURROW_ALONE"] != nil, "measures the whole process: run alone with BURROW_ALONE=1")) func readingABigFileDoesNotHoldWhatItRead() throws {
        let url = try Self.scratch("big")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.sparse(url, bytes: 1 << 30)
        let before = Self.footprint()
        let file = try #require(ReadableFile(url))
        var read = 0
        for index in 0..<16_384 { read += file.read(at: UInt64(index) << 16, size: 1 << 16)?.count ?? 0 }
        #expect(read == 1 << 30)
        #expect(Self.footprint() - before < 128 << 20)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BURROW_ALONE"] != nil, "measures the whole process: run alone with BURROW_ALONE=1")) func chunkingABigFileDoesNotHoldWhatItRead() throws {
        let url = try Self.scratch("big")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.sparse(url, bytes: 512 << 20)
        let before = Self.footprint()
        let chunks = try Chunker.chunks(of: url)
        #expect(chunks.reduce(UInt64(0)) { $0 + UInt64($1.size) } == 512 << 20)
        #expect(Self.footprint() - before < 128 << 20)
    }
    #endif
}
