import BurrowCore
@testable import BurrowChats
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct KeepingTests {
    let world = chatsWorld()

    static func photos(space: UInt64 = 10_000_000) -> AttachmentKeeping {
        AttachmentKeeping(mediaTypes: ["image/"], largestFile: 200_000, space: space)
    }

    func send(_ name: String, _ mediaType: String = "image/jpeg", bytes: Int = 70_000, seed: UInt64, from sender: World.Node, to reader: World.Node) async throws -> (file: FileRef, data: Data) {
        let data = FileTests.noise(bytes, seed: seed)
        try data.write(to: sender.folder.appending(path: name))
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: name)), name: name, mediaType: mediaType)
        world.advance(seconds: 1)
        _ = try await sender.conversations.send(Draft(.text(name), attachments: [draft]), to: .pair(reader.peer.person))
        return (FileRef(of: data), data)
    }

    func holds(_ node: World.Node, _ file: FileRef) async -> Bool {
        await node.fileService.heldCopy(of: file.id) != nil
    }

    @Test
    func aPhotoIsFetchedWhenItsMessageArrivesAndServedOnByWhoeverHoldsIt() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let tablet = try await world.device(of: ben)
        await ben.files.keepAttachments(Self.photos())
        await tablet.files.keepAttachments(Self.photos())
        await tablet.setOnline(false)

        let archive = try await send("pack.zip", "application/zip", seed: 1, from: ana, to: ben)
        let poster = try await send("poster.png", "image/png", bytes: 300_000, seed: 2, from: ana, to: ben)
        let photo = try await send("shore.jpg", seed: 3, from: ana, to: ben)
        try await until { await holds(ben, photo.file) }
        #expect(await !holds(ben, archive.file))
        #expect(await !holds(ben, poster.file))
        #expect(await ben.fileService.fetches.isEmpty)

        await ana.setOnline(false)
        await tablet.setOnline(true)
        try await until { await holds(tablet, photo.file) }

        let shown = ben.files.fetch(photo.file, to: FileLocation(root: "app", path: "shown.jpg"))
        let progress = try #require(try await finished(shown))
        #expect(progress.state == .done && progress.downloaded == 0 && progress.reusedLocally == photo.file.size)
        #expect(try Data(contentsOf: ben.folder.appending(path: "shown.jpg")) == photo.data)
        let again = ben.files.fetch(photo.file, to: FileLocation(root: "app", path: "shown.jpg"))
        #expect(try await finished(again)?.state == .done)
        #expect(await ben.fileService.heldCopy(of: photo.file.id)?.stored == true)
    }

    @Test
    func settingTheRuleFetchesWhatArrivedBeforeAndOnlyTheNewestStayWithinTheSpace() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let first = try await send("first.jpg", seed: 11, from: ana, to: ben)
        let second = try await send("second.jpg", seed: 12, from: ana, to: ben)
        try await until { try await ben.messages(.pair(ana.peer.person)).count == 2 }
        #expect(await !holds(ben, second.file))

        await ben.files.keepAttachments(Self.photos(space: 100_000))
        try await until { await holds(ben, second.file) }
        #expect(await !holds(ben, first.file))
        #expect(await ben.fileService.fetches.isEmpty)

        let third = try await send("third.jpg", seed: 13, from: ana, to: ben)
        try await until { await holds(ben, third.file) }
        try await until { await !holds(ben, second.file) }
        #expect(await ben.fileService.fetches.isEmpty)

        await ben.files.keepAttachments(nil)
        #expect(await !holds(ben, third.file))
    }

    @Test
    func aPhotoWithAnOriginalKeepsItsShownCopyFirstAndTheOriginalWhenThereIsSpace() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let shown = FileTests.noise(20_000, seed: 31)
        let picked = FileTests.noise(120_000, seed: 32)
        try shown.write(to: ana.folder.appending(path: "cliff.jpg"))
        try picked.write(to: ana.folder.appending(path: "cliff.png"))
        let original = AttachmentDraft.Original(source: .inPlace(FileLocation(root: "app", path: "cliff.png")), name: "cliff.png", mediaType: "image/png")
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: "cliff.jpg")), name: "cliff.jpg", mediaType: "image/jpeg", original: original)
        let older = try await send("older.jpg", seed: 33, from: ana, to: ben)
        world.advance(seconds: 1)
        _ = try await ana.conversations.send(Draft(.text("the cliff"), attachments: [draft]), to: .pair(ben.peer.person))
        try await until { try await ben.messages(.pair(ana.peer.person)).count == 2 }
        let attachment = try #require(try await ben.messages(.pair(ana.peer.person)).first { $0.content == .text("the cliff") }?.attachments.first)
        #expect(attachment.file == FileRef(of: shown))
        #expect(attachment.original == AttachmentOriginal(file: FileRef(of: picked), name: "cliff.png", mediaType: "image/png"))

        await ben.files.keepAttachments(Self.photos(space: 100_000))
        try await until { await holds(ben, attachment.file) }
        try await until { await holds(ben, older.file) }
        #expect(await !holds(ben, FileRef(of: picked)))
        #expect(await ben.fileService.fetches.isEmpty)

        await ben.files.keepAttachments(Self.photos(space: 1_000_000))
        try await until { await holds(ben, FileRef(of: picked)) }
    }

    @Test
    func aPhotoBeingShownWhileItIsKeptCrossesTheNetworkOnce() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let photo = try await send("dune.jpg", seed: 21, from: ana, to: ben)
        try await until { try await ben.messages(.pair(ana.peer.person)).count == 1 }
        await ana.setOnline(false)

        await ben.files.keepAttachments(Self.photos())
        let keeper = try #require(await ben.fileService.fetches.values.first { $0.kept })
        let shown = ben.files.fetch(photo.file, to: FileLocation(root: "app", path: "dune.jpg"))
        try await until { await latest(shown)?.state == .waitingForSource }
        _ = await latest(keeper)

        await ana.setOnline(true)
        #expect(try await finished(shown)?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "dune.jpg")) == photo.data)
        try await until { await ben.fileService.fetches.isEmpty }
        let crossed = (await latest(shown)?.downloaded ?? 0) + (await latest(keeper)?.downloaded ?? 0)
        #expect(crossed == photo.file.size)
    }

    @Test
    func keptFilesStayWhenTheWantedOnesCantBeRead() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        await ben.files.keepAttachments(Self.photos())
        let photo = try await send("quay.jpg", seed: 41, from: ana, to: ben)
        try await until { await holds(ben, photo.file) }

        try await ben.whileUnreadable(FileList.chats.rawValue) {
            await ben.fileService.keepUp()
            await ben.files.keepAttachments(Self.photos())
        }
        #expect(await holds(ben, photo.file))
    }
}
