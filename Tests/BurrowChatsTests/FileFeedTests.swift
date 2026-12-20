import BurrowCore
@testable import BurrowChats
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct FileFeedTests {
    let world = chatsWorld()

    private func offered(_ bytes: Data) async throws -> (World.Node, World.Node, FileRef) {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        try bytes.write(to: ana.folder.appending(path: "game.img"))
        let ref = try await ana.files.add(.copy(ana.folder.appending(path: "game.img")), readers: .messageReaders)
        return (ana, ben, ref)
    }

    @Test
    func aWholeFileFedWhileNoSourceAnswersFinishesTheFetch() async throws {
        let bytes = FileTests.noise(1_200_000, seed: 61)
        let (ana, ben, ref) = try await offered(bytes)
        await ana.setOnline(false)
        try bytes.write(to: ben.folder.appending(path: "cable"))
        let fetch = ben.files.fetch(ref, to: FileLocation(root: "app", path: "game.img"), route: .any)
        await fetch.feed(from: FileLocation(root: "app", path: "cable"))
        let done = try #require(try await finished(fetch))
        #expect(done.state == .done)
        #expect(done.heldFromStart == ref.size)
        #expect(try Data(contentsOf: ben.folder.appending(path: "game.img")) == bytes)
    }

    @Test
    func aFetchTakesTheBlocksAFeedHoldsAndAsksSourcesOnlyForTheRest() async throws {
        let bytes = FileTests.noise(1_500_000, seed: 62)
        let (ana, ben, ref) = try await offered(bytes)
        let first = ben.files.fetch(ref, to: FileLocation(root: "app", path: "first.img"), route: .any)
        #expect(try await finished(first)?.state == .done)
        try FileManager.default.removeItem(at: ben.folder.appending(path: "first.img"))
        await ana.setOnline(false)
        let half = bytes.count / 2
        let cable = ben.folder.appending(path: "cable")
        FileManager.default.createFile(atPath: cable.path, contents: nil)
        let handle = try FileHandle(forWritingTo: cable)
        try handle.seek(toOffset: UInt64(half))
        try handle.write(contentsOf: bytes[half...])
        try handle.close()
        let fetch = ben.files.fetch(ref, to: FileLocation(root: "app", path: "game.img"), route: .any)
        await fetch.feed(from: FileLocation(root: "app", path: "cable"))
        #expect(try await eventually { await latest(fetch)?.state == .waitingForSource })
        let waiting = try #require(await latest(fetch))
        #expect(waiting.downloaded >= UInt64(bytes.count - half - Chunker.maximum))
        #expect(waiting.downloaded < UInt64(bytes.count - half + Chunker.maximum))
        #expect(waiting.heldFromStart == 0)
        await ana.setOnline(true)
        let done = try #require(try await finished(fetch))
        #expect(done.state == .done)
        #expect(done.heldFromStart == ref.size)
        #expect(try Data(contentsOf: ben.folder.appending(path: "game.img")) == bytes)
    }

    @Test
    func aFedFileWithOtherBytesIsNotTakenAndTheSourcesServeTheFile() async throws {
        let bytes = FileTests.noise(900_000, seed: 63)
        let (_, ben, ref) = try await offered(bytes)
        try FileTests.noise(bytes.count, seed: 64).write(to: ben.folder.appending(path: "cable"))
        let fetch = ben.files.fetch(ref, to: FileLocation(root: "app", path: "game.img"), route: .any)
        await fetch.feed(from: FileLocation(root: "app", path: "cable"))
        #expect(try await finished(fetch)?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "game.img")) == bytes)
    }
}
