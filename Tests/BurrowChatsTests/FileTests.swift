import BurrowCore
@testable import BurrowChats
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(2)))
struct FileTests {
    let world = chatsWorld()

    static func noise(_ count: Int, seed: UInt64) -> Data {
        var state = seed
        return Data((0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 33)
        })
    }

    @Test
    func chunksDependOnContentSoAnInsertionChangesOnlyNearbyChunks() {
        let data = Self.noise(3 * 1024 * 1024, seed: 7)
        let chunks = Chunker.chunks(of: data)
        #expect(chunks.dropLast().allSatisfy { Int($0.size) >= Chunker.minimum && Int($0.size) <= Chunker.maximum })
        #expect(chunks.reduce(0) { $0 + Int($1.size) } == data.count)
        #expect((24...96).contains(chunks.count))
        let shifted = Chunker.chunks(of: Data([42]) + data)
        #expect(Set(shifted.map(\.hash)).intersection(chunks.map(\.hash)).count >= chunks.count - 2)
    }

    @Test
    func aBigChunkListBecomesItsOwnChunkedFile() throws {
        let chunks = (0..<60_000).map { index in ChunkInfo(hash: Data(repeating: UInt8(index % 251), count: 31) + Data([UInt8(index % 256)]), size: 65_536) }
        let (root, blocks) = Chunker.blocks(for: chunks)
        let rootBlock = try #require(blocks[root])
        let top = try #require(Chunker.list(rootBlock))
        #expect(top.level == 1)
        let joined = top.chunks.reduce(into: Data()) { $0.append(blocks[$1.hash] ?? Data()) }
        #expect(Chunker.list(joined)?.chunks == chunks)
    }

    @Test
    func anAttachmentTravelsWithItsMessageAndIsFetchedByItsReadersOnly() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ana, ben)
        try await world.befriend(ana, cy)
        let bytes = Self.noise(1_500_000, seed: 1)
        try bytes.write(to: ana.folder.appending(path: "trail.gpx"))
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: "trail.gpx")), name: "trail.gpx", mediaType: "application/gpx+xml")
        _ = try await ana.conversations.send(Draft(.text("the route"), attachments: [draft]), to: .pair(ben.peer.person))
        #expect(try await eventually { try await ben.messages(.pair(ana.peer.person)).first?.attachments.count == 1 })
        let attachment = try #require(try await ben.messages(.pair(ana.peer.person)).first?.attachments.first)
        #expect(attachment.file.size == UInt64(bytes.count))

        let fetch = ben.files.fetch(attachment.file, to: FileLocation(root: "app", path: "inbox/trail.gpx"))
        #expect(try await finished(fetch)?.downloaded == UInt64(bytes.count))
        #expect(try Data(contentsOf: ben.folder.appending(path: "inbox/trail.gpx")) == bytes)

        let tablet = try await world.device(of: ben)
        let fromBoth = tablet.files.fetch(attachment.file, to: FileLocation(root: "app", path: "copy.gpx"))
        #expect(try await finished(fromBoth)?.state == .done)

        let early = cy.files.fetch(attachment.file, to: FileLocation(root: "app", path: "early.gpx"))
        #expect(try await eventually { await latest(early)?.state == .waitingForSource })
        #expect(!FileManager.default.fileExists(atPath: cy.folder.appending(path: "early.gpx").path))
        _ = try await ana.conversations.send(Draft(.text("for you too"), attachments: [draft]), to: .pair(cy.peer.person))
        #expect(try await finished(early)?.state == .done)
        #expect(try Data(contentsOf: cy.folder.appending(path: "early.gpx")) == bytes)
    }

    @Test
    func aFileRefOfTheBytesIsWhatAddingThoseBytesGives() async throws {
        let ana = try await world.person(named: "Ana")
        for (name, count) in [("small.jpg", 20_000), ("big.bin", 1_500_000)] {
            let bytes = Self.noise(count, seed: UInt64(count))
            try bytes.write(to: ana.folder.appending(path: name))
            let added = try await ana.files.add(.inPlace(FileLocation(root: "app", path: name)), readers: .messageReaders)
            #expect(FileRef(of: bytes) == added)
        }
        #expect(FileRef(of: Data()).size == 0)
    }

    @Test
    func aDirectOnlyFetchWaitsForADirectPathAndGoesOnWhenOneAppears() async throws {
        let (ana, ben, file, bytes) = try await sharedFile(seed: 11)
        world.network.setRoute(.relay("https://relay.example"), between: ana.peer, and: ben.peer)
        let fetch = ben.files.fetch(file, to: FileLocation(root: "app", path: "big.bin"), route: .directOnly)
        #expect(try await eventually { await latest(fetch)?.state == .waitingForDirectPath })
        #expect(!FileManager.default.fileExists(atPath: ben.folder.appending(path: "big.bin").path))
        world.network.setRoute(.direct, between: ana.peer, and: ben.peer)
        #expect(try await finished(fetch)?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "big.bin")) == bytes)
    }

    @Test
    func aDirectOnlyFetchUsesTheRelayOnceAllowed() async throws {
        let (ana, ben, file, bytes) = try await sharedFile(seed: 12)
        world.network.setRoute(.relay("https://relay.example"), between: ana.peer, and: ben.peer)
        let fetch = ben.files.fetch(file, to: FileLocation(root: "app", path: "big.bin"), route: .directOnly)
        #expect(try await eventually { await latest(fetch)?.state == .waitingForDirectPath })
        await fetch.allowRelay()
        #expect(try await finished(fetch)?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "big.bin")) == bytes)
    }

    @Test
    func aSourceThatNeverAnswersDoesNotHoldUpAFetchTheOthersServe() async throws {
        let ana = try await world.person(named: "Ana")
        let sleeper = try await world.device(of: ana)
        let (_, ben, file, bytes) = try await sharedFile(seed: 13, from: ana)
        world.network.setStalled(true, sleeper.peer)
        let fetch = ben.files.fetch(file, to: FileLocation(root: "app", path: "big.bin"), route: .any)
        #expect(try await finished(fetch, within: .seconds(10))?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "big.bin")) == bytes)
    }

    @Test
    func aSourceThatComesBackIsAskedAgainWhileAnotherIsStillDialed() async throws {
        let (ana, ben, file, bytes) = try await sharedFile(seed: 14)
        let tablet = try await world.device(of: ben)
        world.network.setStalled(true, tablet.peer)
        await world.network.setOnline(false, ana.peer)
        let fetch = ben.files.fetch(file, to: FileLocation(root: "app", path: "big.bin"), route: .any)
        #expect(await latest(fetch)?.state != .done)
        try await Task.sleep(for: .milliseconds(300))

        await world.network.setOnline(true, ana.peer)
        _ = try await world.network.node(for: ana.peer).link(to: ben.peer)
        #expect(try await finished(fetch, within: .seconds(10))?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "big.bin")) == bytes)
        world.network.setStalled(false, tablet.peer)
    }

    private func sharedFile(seed: UInt64, from sender: World.Node? = nil) async throws -> (World.Node, World.Node, FileRef, Data) {
        let ana: World.Node
        if let sender { ana = sender } else { ana = try await world.person(named: "Ana") }
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let bytes = Self.noise(1_500_000, seed: seed)
        try bytes.write(to: ana.folder.appending(path: "big.bin"))
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: "big.bin")), name: "big.bin", mediaType: "application/octet-stream")
        _ = try await ana.conversations.send(Draft(.text("the build"), attachments: [draft]), to: .pair(ben.peer.person))
        #expect(try await eventually { try await ben.messages(.pair(ana.peer.person)).first?.attachments.count == 1 })
        let file = try #require(try await ben.messages(.pair(ana.peer.person)).first?.attachments.first?.file)
        return (ana, ben, file, bytes)
    }

    @Test
    func aNewVersionReusesTheChunksAlreadyOnTheDevice() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let old = Self.noise(2_000_000, seed: 3)
        var new = old
        new.replaceSubrange(1_000_000..<1_000_010, with: Data(repeating: 0, count: 40))
        try old.write(to: ben.folder.appending(path: "mod-v1.pak"))
        _ = try await ben.files.add(.inPlace(FileLocation(root: "app", path: "mod-v1.pak")), readers: .ownDevices)
        try new.write(to: ana.folder.appending(path: "mod-v2.pak"))
        let ref = try await ana.files.add(.copy(ana.folder.appending(path: "mod-v2.pak")), readers: .messageReaders)
        let fetch = ben.files.fetch(ref, to: FileLocation(root: "app", path: "mod-v2.pak"))
        let finishedFetch = try await finished(fetch)
        let done = try #require(finishedFetch)
        #expect(done.reusedLocally > UInt64(new.count) * 8 / 10)
        #expect(done.downloaded < UInt64(new.count) / 5)
        #expect(try Data(contentsOf: ben.folder.appending(path: "mod-v2.pak")) == new)
    }

    @Test
    func aFetchedFileThatMovedIsReusedOnceItsNewPlaceIsKnown() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let manager = FileManager.default
        var versions: [Data] = [Self.noise(2_000_000, seed: 61)]
        for place in [500_000, 1_500_000] {
            var next = versions[0]
            next.replaceSubrange(place..<place + 10, with: Data(repeating: 0, count: 40))
            versions.append(next)
        }
        var refs: [FileRef] = []
        for (index, bytes) in versions.enumerated() {
            try bytes.write(to: ana.folder.appending(path: "v\(index)"))
            refs.append(try await ana.files.add(.inPlace(FileLocation(root: "app", path: "v\(index)")), readers: .messageReaders))
        }
        #expect(try await finished(ben.files.fetch(refs[0], to: FileLocation(root: "app", path: "download")))?.state == .done)
        try manager.moveItem(at: ben.folder.appending(path: "download"), to: ben.folder.appending(path: "kept"))

        let unaware = try await finished(ben.files.fetch(refs[1], to: FileLocation(root: "app", path: "first")))
        #expect(unaware?.reusedLocally == 0)
        try manager.removeItem(at: ben.folder.appending(path: "first"))

        #expect(await ben.files.moved(refs[0], to: FileLocation(root: "app", path: "kept")))
        let last = try await finished(ben.files.fetch(refs[2], to: FileLocation(root: "app", path: "second")))
        let aware = try #require(last)
        #expect(aware.reusedLocally > UInt64(versions[2].count) * 7 / 10)
        #expect(aware.reusedLocally + aware.downloaded == UInt64(versions[2].count))
        #expect(try Data(contentsOf: ben.folder.appending(path: "second")) == versions[2])
    }

    @Test
    func aMoveIsRefusedForAFileThatIsNotTheOneKnown() async throws {
        let ana = try await world.person(named: "Ana")
        try Self.noise(300_000, seed: 62).write(to: ana.folder.appending(path: "part"))
        let here = FileLocation(root: "app", path: "part"), there = FileLocation(root: "app", path: "moved")
        let ref = try await ana.files.add(.inPlace(here), readers: .ownDevices)
        #expect(await !ana.files.moved(ref, to: there))
        let other = ana.folder.appending(path: "moved")
        try Self.noise(300_000, seed: 63).write(to: other)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: other.path)
        #expect(await !ana.files.moved(ref, to: there))
        #expect(await !ana.files.moved(FileRef(of: Data("other".utf8)), to: here))
        #expect(await ana.files.moved(ref, to: here))
    }

    @Test
    func aFetchThatWaitedStillCountsWhatItReused() async throws {
        let (ana, ben, file, bytes) = try await sharedFile(seed: 64)
        var near = bytes
        near.replaceSubrange(700_000..<700_010, with: Data(repeating: 0, count: 40))
        try near.write(to: ben.folder.appending(path: "near.bin"))
        _ = try await ben.files.add(.inPlace(FileLocation(root: "app", path: "near.bin")), readers: .ownDevices)
        world.network.setRoute(.relay("https://relay.example"), between: ana.peer, and: ben.peer)
        let fetch = ben.files.fetch(file, to: FileLocation(root: "app", path: "big.bin"), route: .directOnly)
        #expect(try await eventually { await latest(fetch)?.state == .waitingForDirectPath })
        await fetch.allowRelay()
        let last = try await finished(fetch)
        let done = try #require(last)
        #expect(done.reusedLocally > UInt64(bytes.count) / 2)
        #expect(done.reusedLocally + done.downloaded == UInt64(bytes.count))
        #expect(try Data(contentsOf: ben.folder.appending(path: "big.bin")) == bytes)
    }

    @Test
    func addingAFileWhoseSizeAndDateAreUnchangedReusesItsEntry() async throws {
        let ana = try await world.person(named: "Ana")
        let path = ana.folder.appending(path: "image.bin")
        try Self.noise(300_000, seed: 21).write(to: path)
        let location = FileLocation(root: "app", path: "image.bin")
        let first = try await ana.files.add(.inPlace(location), readers: .ownDevices)
        let stamp = try #require(try FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate] as? Date)
        try Self.noise(300_000, seed: 22).write(to: path)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: path.path)
        #expect(try await ana.files.add(.inPlace(location), readers: .messageReaders) == first)
        try FileManager.default.setAttributes([.modificationDate: stamp.addingTimeInterval(5)], ofItemAtPath: path.path)
        #expect(try await ana.files.add(.inPlace(location), readers: .messageReaders) != first)
    }

    @Test
    func aFetchAsksAgainWhenItsHolderLinksWhileItIsStillAsking() async throws {
        let (ana, ben, ref, bytes) = try await sharedFile(seed: 13)
        await ana.setOnline(false)
        let network = HeldNetwork(ben.router.network(for: []))
        let service = FileService(me: ben.peer, store: await ben.fileService.store, membership: await ben.fileService.membership, network: network, roots: ["app": ben.folder], storage: ben.folder.appending(path: "held"), now: { 0 })
        await service.start(membershipChanges: AsyncStream { $0.finish() })
        let fetch = service.fetch(ref, to: FileLocation(root: "app", path: "map.bin"), route: .any)
        for await _ in network.dialed { break }
        await ana.setOnline(true)
        try await until { await service.linked.contains(ana.peer) }
        network.release()
        #expect(try await finished(fetch)?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "map.bin")) == bytes)
        await service.close()
    }

    @Test
    func closingEndsEveryFetchAndKeepsWhatAlreadyCame() async throws {
        let (ana, ben, ref, _) = try await sharedFile(seed: 14)
        await ana.setOnline(false)
        let network = HeldNetwork(ben.router.network(for: []))
        let service = FileService(me: ben.peer, store: await ben.fileService.store, membership: await ben.fileService.membership, network: network, roots: ["app": ben.folder], storage: ben.folder.appending(path: "held"), now: { 0 })
        await service.start(membershipChanges: AsyncStream { $0.finish() })
        func fetch(_ name: String) -> any FileFetch { service.fetch(ref, to: FileLocation(root: "app", path: name), route: .any) }
        let running = fetch("running.bin")
        for await _ in network.dialed { break }
        let paused = fetch("paused.bin")
        await paused.pause()
        let behind = fetch("behind.bin")
        try await until { await service.fetches.count == 3 }
        let partial = FileService.partial(ben.folder.appending(path: "running.bin"), for: ref.id)
        try Data([1]).write(to: partial)
        let justAsked = fetch("asked.bin")
        await service.close()
        let late = fetch("late.bin")
        let ends = [running, paused, behind, justAsked, late].map { Drain($0.progress) }
        try await until { ends.allSatisfy(\.isOver) }
        #expect(FileManager.default.fileExists(atPath: partial.path))
        await paused.resume()
        #expect(await service.fetches.isEmpty)
        network.release()
    }

    @Test
    func aRefusedFetchGoesOnOnceItsHolderMayServeIt() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let bytes = Self.noise(70_000, seed: 51)
        try bytes.write(to: ana.folder.appending(path: "face.jpg"))
        let ref = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "face.jpg")), readers: .messageReaders)
        _ = try await ben.network.link(to: ana.peer)
        let fetch = ben.files.fetch(ref, to: FileLocation(root: "app", path: "face.jpg"))
        #expect(try await eventually { await latest(fetch)?.state == .waitingForSource })
        #expect(!FileManager.default.fileExists(atPath: ben.folder.appending(path: "face.jpg").path))
        try await world.befriend(ana, ben)
        #expect(try await finished(fetch)?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "face.jpg")) == bytes)
    }

    @Test
    func aFetchIsServedByTheSourceThatHoldsTheFileWhateverTheOthersAnswer() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ana, ben)
        try await world.befriend(cy, ben)
        for round in 0..<12 {
            let bytes = Self.noise(70_000, seed: UInt64(100 + round))
            try bytes.write(to: ana.folder.appending(path: "shot-\(round).jpg"))
            let ref = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "shot-\(round).jpg")), readers: .messageReaders)
            let fetch = ben.files.fetch(ref, to: FileLocation(root: "app", path: "shot-\(round).jpg"))
            var states: [FileProgress.State] = []
            for await progress in fetch.progress { states.append(progress.state) }
            #expect(states.last == .done)
            #expect(!states.contains(.waitingForSource))
        }
    }

    @Test
    func aFetchWaitsForAnOfflineHolderAndAChangedFileIsNoLongerOffered() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let path = ana.folder.appending(path: "clip.mov")
        try Self.noise(400_000, seed: 9).write(to: path)
        let ref = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "clip.mov")), readers: .messageReaders)
        await ana.setOnline(false)
        let fetch = ben.files.fetch(ref, to: FileLocation(root: "app", path: "clip.mov"))
        #expect(try await eventually { await latest(fetch)?.state == .waitingForSource })
        await ana.setOnline(true)
        #expect(try await finished(fetch)?.state == .done)

        try await Task.sleep(for: .milliseconds(1100))
        try Self.noise(400_000, seed: 10).write(to: path)
        let again = ben.files.fetch(ref, to: FileLocation(root: "app", path: "other/clip.mov"))
        #expect(try await finished(again)?.state == .done)
        await ben.fileService.stopOffering(ref)
        let third = ben.files.fetch(ref, to: FileLocation(root: "app", path: "third.mov"))
        #expect(try await eventually { await latest(third)?.state == .waitingForSource })
    }

    @Test
    func aRetryAfterAFailedRegistrationKeepsTheFetchedBytes() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let bytes = Self.noise(70_000, seed: 37)
        try bytes.write(to: ana.folder.appending(path: "original"))
        let ref = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "original")), readers: .messageReaders)
        let destination = FileLocation(root: "app", path: "copy")
        try await ben.fileService.write { db in
            try db.execute(sql: "CREATE TRIGGER failing BEFORE INSERT ON file_entries BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        }
        let first = ben.files.fetch(ref, to: destination)
        try await until { if case .failed = await latest(first)?.state { true } else { false } }
        try await ben.fileService.write { db in try db.execute(sql: "DROP TRIGGER failing") }
        let second = ben.files.fetch(ref, to: destination)
        #expect(try await finished(second)?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "copy")) == bytes)
    }

    @Test
    func aFetchThatCannotWriteFailsAndARetryKeepsWhatItWrote() async throws {
        let (_, ben, ref, bytes) = try await sharedFile(seed: 14)
        let room = Room(bytes.count / 3)
        let full = FileService(
            me: ben.peer, store: await ben.fileService.store, membership: await ben.fileService.membership, network: ben.router.network(for: []),
            roots: ["app": ben.folder], storage: ben.folder.appending(path: "held"), now: { 0 },
            partials: { url throws(BurrowError) in FillingPartial(try PartialFile(url), room: room) }
        )
        await full.start(membershipChanges: AsyncStream { $0.finish() })
        let destination = FileLocation(root: "app", path: "full.bin")
        let first = full.fetch(ref, to: destination, route: .any)
        try await until { if case .failed(.storageFull) = await latest(first)?.state { true } else { false } }
        let written = try #require(await latest(first)).downloaded
        #expect(written > 0)
        await full.close()
        #expect(FileManager.default.fileExists(atPath: FileService.partial(ben.folder.appending(path: "full.bin"), for: ref.id).path))

        let second = ben.files.fetch(ref, to: destination)
        #expect(try await finished(second)?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "full.bin")) == bytes)
    }

    @Test
    func aResumedFetchChecksThePartialFileInsteadOfTrustingIt() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let bytes = Self.noise(70_000, seed: 41)
        try bytes.write(to: ana.folder.appending(path: "original"))
        let ref = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "original")), readers: .messageReaders)
        let url = ben.folder.appending(path: "copy")
        try Data(count: bytes.count).write(to: FileService.partial(url, for: ref.id))
        let fetch = ben.files.fetch(ref, to: FileLocation(root: "app", path: "copy"))
        #expect(try await finished(fetch)?.state == .done)
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test
    func aPartialFileThatWasOnlyExtendedIsFetchedInFullAndKeepsWhatItAlreadyHolds() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let bytes = Self.noise(300_000, seed: 53)
        try bytes.write(to: ana.folder.appending(path: "original"))
        let ref = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "original")), readers: .messageReaders)
        let url = ben.folder.appending(path: "copy")
        let partial = FileService.partial(url, for: ref.id)
        #expect(FileManager.default.createFile(atPath: partial.path, contents: nil))
        let handle = try FileHandle(forWritingTo: partial)
        try handle.truncate(atOffset: UInt64(bytes.count))
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: bytes.prefix(100_000))
        try handle.close()
        let fetch = ben.files.fetch(ref, to: FileLocation(root: "app", path: "copy"))
        #expect(try await finished(fetch)?.state == .done)
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test
    func twoVersionsFetchedToOnePathKeepTheirOwnPartialFiles() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let old = Self.noise(70_000, seed: 43)
        let new = Self.noise(70_000, seed: 47)
        try old.write(to: ana.folder.appending(path: "old"))
        try new.write(to: ana.folder.appending(path: "new"))
        let oldRef = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "old")), readers: .messageReaders)
        let newRef = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "new")), readers: .messageReaders)
        let url = ben.folder.appending(path: "copy")
        #expect(FileService.partial(url, for: oldRef.id) != FileService.partial(url, for: newRef.id))
        let first = ben.files.fetch(oldRef, to: FileLocation(root: "app", path: "copy"))
        let second = ben.files.fetch(newRef, to: FileLocation(root: "app", path: "copy"))
        await first.cancel()
        #expect(try await finished(second)?.state == .done)
        #expect(try Data(contentsOf: url) == new)
    }

    @Test func theLastFetchToAPathIsTheOneThatStays() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let versions = (0..<2).map { Self.noise(100, seed: 60 + UInt64($0)) }
        var refs: [FileRef] = []
        for (index, bytes) in versions.enumerated() {
            try bytes.write(to: ana.folder.appending(path: "\(index)"))
            refs.append(try await ana.files.add(.inPlace(FileLocation(root: "app", path: "\(index)")), readers: .messageReaders))
        }
        for number in 0..<200 {
            let place = FileLocation(root: "app", path: "copy \(number)")
            let first = ben.files.fetch(refs[0], to: place)
            let second = ben.files.fetch(refs[1], to: place)
            await first.cancel()
            try #require(try await finished(second)?.state == .done)
            #expect(try Data(contentsOf: ben.folder.appending(path: "copy \(number)")) == versions[1])
        }
    }
}

final class Room: Sendable {
    let left: Mutex<Int>

    init(_ bytes: Int) {
        left = Mutex(bytes)
    }
}

final class FillingPartial: PartialWriting {
    private let file: PartialFile
    private let room: Room

    init(_ file: PartialFile, room: Room) {
        self.file = file
        self.room = room
    }

    func place(_ data: Data, at offsets: [UInt64]) throws(BurrowError) {
        let fits = room.left.withLock { room in
            guard room >= data.count * offsets.count else { return false }
            room -= data.count * offsets.count
            return true
        }
        guard fits else { throw .storageFull }
        try file.place(data, at: offsets)
    }
}

final class HeldNetwork: Network {
    let dialed: AsyncStream<Void>
    private let base: any Network
    private let entered: AsyncStream<Void>.Continuation
    private let gate: AsyncStream<Void>
    private let opened: AsyncStream<Void>.Continuation

    init(_ base: any Network) {
        self.base = base
        (dialed, entered) = AsyncStream.makeStream()
        (gate, opened) = AsyncStream.makeStream()
    }

    var links: AsyncStream<any Link> { base.links }

    func release() {
        opened.finish()
    }

    func link(to peer: PeerDevice) async throws(ChannelError) -> any Link {
        let result: Result<any Link, ChannelError>
        do { result = .success(try await base.link(to: peer)) } catch { result = .failure(error) }
        entered.yield()
        for await _ in gate {}
        return try result.get()
    }
}

final class Drain: Sendable {
    private let over = Mutex(false)

    init<Element: Sendable>(_ stream: AsyncStream<Element>) {
        Task {
            for await _ in stream {}
            over.withLock { $0 = true }
        }
    }

    var isOver: Bool { over.withLock { $0 } }
}

let progressSeen = ProgressLog()

final class ProgressLog: Sendable {
    private struct Watched {
        let fetch: any FileFetch
        var progress: FileProgress?
    }

    private let watched = Mutex<[ObjectIdentifier: Watched]>([:])

    func watch(_ fetch: any FileFetch) {
        let id = ObjectIdentifier(fetch as AnyObject)
        let isNew = watched.withLock { watched in
            guard watched[id] == nil else { return false }
            watched[id] = Watched(fetch: fetch)
            return true
        }
        guard isNew else { return }
        Task {
            for await progress in fetch.progress { self.watched.withLock { $0[id]?.progress = progress } }
        }
    }

    func value(_ fetch: any FileFetch) -> FileProgress? {
        watched.withLock { $0[ObjectIdentifier(fetch as AnyObject)]?.progress }
    }
}

func latest(_ fetch: any FileFetch) async -> FileProgress? {
    progressSeen.watch(fetch)
    return progressSeen.value(fetch)
}

func finished(_ fetch: any FileFetch, within timeout: Duration = .seconds(10)) async throws -> FileProgress? {
    _ = try await eventually(timeout) { await latest(fetch)?.state == .done }
    return await latest(fetch)
}
