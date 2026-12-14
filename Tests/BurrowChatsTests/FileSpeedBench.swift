import BurrowCore
@testable import BurrowChats
import BurrowNetwork
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestNetwork
import BurrowTestSupport
import BurrowTestWorld
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(10)))
struct FileSpeedBench {
    let world = chatsWorld(live: true)

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BURROW_FILE_BENCH_MB"] != nil))
    func fetchSpeedOverRealLinks() async throws {
        let megabytes = Int(ProcessInfo.processInfo.environment["BURROW_FILE_BENCH_MB"] ?? "256") ?? 256
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        func person(_ name: String) async throws -> World.Node {
            let created = try LocalPerson.create(at: world.now)
            let wiring = Wiring(store: try Store.inMemory(schemas: world.schemas), secrets: MemorySecrets(), boards: try await Boards.start(boards.settings(only: [.nostr]))) { local, directory, addresses in
                try await net.device(local, directory: directory, addresses: addresses).network
            }
            let node = try await world.node(created.person, list: created.list, wiring: wiring)
            try await node.people.setProfile(Profile(name: name))
            return node
        }
        let ana = try await person("Ana")
        let ben = try await person("Ben")
        let invite = try await ana.area.makeInvite(uses: 1, validFor: .seconds(3600))
        try await ben.area.sendRequest(to: try await ben.area.lookUp(invite: invite.link))
        try await until(.seconds(30)) { await ana.relation(of: ben.peer.person) == .requestReceived }
        try await ana.area.accept(ben.peer.person)
        try await until(.seconds(30)) { await ben.chats.canWrite(LogScope(.pair(ana.peer.person), me: ben.peer.person)) }

        var generator = SystemRandomNumberGenerator()
        let url = ben.folder.appending(path: "big.dat")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        for _ in 0..<megabytes {
            try handle.write(contentsOf: Data((0..<(1 << 20) / 8).flatMap { _ in withUnsafeBytes(of: generator.next() as UInt64) { Array($0) } }))
        }
        try handle.close()
        let added = ContinuousClock.now
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: "big.dat")), name: "big.dat", mediaType: "application/octet-stream")
        let id = try await ben.conversations.send(Draft(.text("big"), attachments: [draft]), to: .pair(ana.peer.person))
        print("bench: add+send \(ContinuousClock.now - added)")
        let scope = Scope.pair(ben.peer.person)
        let theirs = MessageID(scope: scope, author: id.author, sequence: id.sequence)
        try await until(.seconds(60)) { try await ana.message(theirs)?.attachments.first != nil }
        let attachment = try #require(try await ana.message(theirs)?.attachments.first)
        let started = ContinuousClock.now
        let fetch = ana.files.fetch(attachment.file, to: FileLocation(root: "app", path: "got.dat"))
        #expect(try await finished(fetch, within: .seconds(600))?.state == .done)
        let elapsed = ContinuousClock.now - started
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print(String(format: "bench: fetched %d MB in %.2f s = %.1f MB/s", megabytes, seconds, Double(megabytes) * 1.048576 / seconds))
        await ana.close()
        await ben.close()
        await boards.stop()
        await net.stop()
    }
}
