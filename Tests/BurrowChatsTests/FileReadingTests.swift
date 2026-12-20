import Foundation
import Testing
@testable import BurrowChats
#if canImport(Darwin)
import Darwin
#endif

struct FileReadingTests {
    @Test func aSpotIsReadWholeOrNotAtAll() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "burrow-spot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "file")
        let bytes = Data((0..<5_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try bytes.write(to: url)
        #expect(FileService.read(FileSpot(url: url, offset: 1_000, size: 500)) == bytes[1_000..<1_500])
        #expect(FileService.read(FileSpot(url: url, offset: 4_900, size: 101)) == nil)
        #expect(FileService.read(FileSpot(url: folder.appending(path: "gone"), offset: 0, size: 1)) == nil)
    }

    #if canImport(Darwin)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BURROW_ALONE"] != nil, "measures the whole process: run alone with BURROW_ALONE=1")) func checkingEverySpotOfABigFileDoesNotHoldWhatItRead() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "burrow-spots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "partial")
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 1 << 30)
        try handle.close()
        let before = footprint()
        var read = 0
        for index in 0..<16_384 { read += FileService.read(FileSpot(url: url, offset: UInt64(index) << 16, size: 1 << 16))?.count ?? 0 }
        #expect(read == 1 << 30)
        #expect(footprint() - before < 128 << 20)
    }

    private func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
    #endif
}
