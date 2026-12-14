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

@Suite(.serialized, .timeLimit(.minutes(3)))
struct NetworkChatTests {
    let world = chatsWorld(live: true)

    @Test
    func friendsChatAndShareAFileOverRealLinks() async throws {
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

        let bytes = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 7) })
        try bytes.write(to: ben.folder.appending(path: "save.dat"))
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: "save.dat")), name: "save.dat", mediaType: "application/octet-stream")
        let id = try await ben.conversations.send(Draft(.text("rooftop at eight?"), attachments: [draft]), to: .pair(ana.peer.person))
        let scope = Scope.pair(ben.peer.person)
        try await until(.seconds(30)) { await ana.item(scope)?.unread == 1 }
        try await until(.seconds(30)) { try await ben.message(id)?.status == .delivered }
        let theirs = MessageID(scope: scope, author: id.author, sequence: id.sequence)
        try await ana.conversations.markRead([theirs])
        try await until(.seconds(30)) { try await ben.message(id)?.status == .read }

        let attachment = try #require(try await ana.message(theirs)?.attachments.first)
        let fetch = ana.files.fetch(attachment.file, to: FileLocation(root: "app", path: "from-ben.dat"))
        #expect(try await finished(fetch, within: .seconds(30))?.state == .done)
        #expect(try Data(contentsOf: ana.folder.appending(path: "from-ben.dat")) == bytes)

        await ana.close()
        await ben.close()
        await boards.stop()
        await net.stop()
    }
}
