import BurrowCore
import BurrowFake
import Foundation
import Testing

@MainActor
struct FilesTests {
    @Test func inPlaceFilesAreNamedByRootAndRelativePath() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "burrow-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let installs = base.appending(path: "installs")
        let downloads = base.appending(path: "downloads")
        try FileManager.default.createDirectory(at: installs.appending(path: "chunks"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Data("chunk".utf8).write(to: installs.appending(path: "chunks/one"))
        let fake = FakeBurrow(.fresh("Ren"))
        fake.fileRoots = ["installs": installs, "downloads": downloads]
        let file = try await fake.burrow.files.add(.inPlace(FileLocation(root: "installs", path: "chunks/one")), readers: .ownDevices)
        #expect(file.size == 5)
        await #expect(throws: BurrowError.notFound) {
            try await fake.burrow.files.add(.inPlace(FileLocation(root: "installs", path: "../outside")), readers: .ownDevices)
        }
        var progress = fake.burrow.files.fetch(file, to: FileLocation(root: "downloads", path: "one")).progress.makeAsyncIterator()
        var last: FileProgress?
        while let update = await progress.next() { last = update }
        #expect(last?.state == .done)
        #expect(try Data(contentsOf: downloads.appending(path: "one")) == Data("chunk".utf8))
    }

    @Test func aCopiedFileOutlivesItsSource() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "burrow-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let downloads = base.appending(path: "downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let source = base.appending(path: "draft")
        try Data("photo".utf8).write(to: source)
        let fake = FakeBurrow(.fresh("Ren"))
        fake.fileRoots = ["downloads": downloads]
        let file = try await fake.burrow.files.add(.copy(source), readers: .messageReaders)
        try FileManager.default.removeItem(at: source)
        var progress = fake.burrow.files.fetch(file, to: FileLocation(root: "downloads", path: "photo")).progress.makeAsyncIterator()
        var last: FileProgress?
        while let update = await progress.next() { last = update }
        #expect(last?.state == .done)
        #expect(try Data(contentsOf: downloads.appending(path: "photo")) == Data("photo".utf8))
        await fake.burrow.close()
    }
}
