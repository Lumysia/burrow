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

    func person(_ name: String, _ net: TestNetwork, _ boards: TestBoards) async throws -> World.Node {
        let created = try LocalPerson.create(at: world.now)
        let wiring = Wiring(store: try Store.inMemory(schemas: world.schemas), secrets: MemorySecrets(), boards: try await Boards.start(boards.settings(only: [.nostr]))) { local, directory, addresses in
            try await net.device(local, directory: directory, addresses: addresses).network
        }
        let node = try await world.node(created.person, list: created.list, wiring: wiring)
        try await node.people.setProfile(Profile(name: name))
        return node
    }

    func befriend(_ one: World.Node, _ other: World.Node) async throws {
        let invite = try await other.area.makeInvite(uses: 1, validFor: .seconds(3600))
        try await one.area.sendRequest(to: try await one.area.lookUp(invite: invite.link))
        try await until(.seconds(30)) { await other.relation(of: one.peer.person) == .requestReceived }
        try await other.area.accept(one.peer.person)
        try await until(.seconds(30)) { await one.chats.canWrite(LogScope(.pair(other.peer.person), me: one.peer.person)) }
    }

    @Test
    func aNewcomerAndARemovedMemberEachGetOnlyTheirWindowOverRealLinks() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let ana = try await person("Ana", net, boards)
        let ben = try await person("Ben", net, boards)
        let dan = try await person("Dan", net, boards)
        try await befriend(ben, ana)
        try await befriend(dan, ana)
        let id = try await ana.groups.create(name: "Trip", members: [GroupMember(person: ben.peer.person, role: .member)])
        _ = try await ana.conversations.send(Draft(.text("before")), to: .group(id))
        try await until(.seconds(30)) { try await ben.messages(.group(id)).count == 1 }
        let before = try await ana.engine.contiguous(in: .group(id)).first { $0.device == ana.peer.device }?.sequence ?? 0

        try await ana.groups.add(dan.peer.person, as: .member, to: id)
        _ = try await ana.conversations.send(Draft(.text("welcome")), to: .group(id))
        try await until(.seconds(30)) { try await dan.messages(.group(id)).map(\.content) == [.text("welcome")] }
        let danHeld = try await dan.engine.database { db in try Int64.fetchAll(db, sql: "SELECT sequence FROM sync_entries WHERE scope = ? AND author = ?", arguments: [LogScope.group(id).key, ana.peer.device.bytes]) }
        #expect(danHeld.allSatisfy { UInt64($0) > before })

        try await ana.groups.remove(ben.peer.person, from: id)
        _ = try await ana.conversations.send(Draft(.text("secret")), to: .group(id))
        try await until(.seconds(30)) { await MainActor.run { ben.directory.groups[id]?.myRole == nil } }
        try await until(.seconds(30)) { try await dan.messages(.group(id)).count == 2 }
        try await Task.sleep(for: .seconds(1))
        let benSees = try await ben.messages(.group(id)).map(\.content)
        #expect(benSees.contains(.text("before")) && !benSees.contains(.text("secret")))

        for node in [ana, ben, dan] { await node.close() }
        await boards.stop()
        await net.stop()
    }

    @Test
    func aMomentAndItsCommentsReachTheAudienceAndNobodyElseOverRealLinks() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        let ana = try await person("Ana", net, boards)
        let ben = try await person("Ben", net, boards)
        let cy = try await person("Cy", net, boards)
        let dan = try await person("Dan", net, boards)
        for friend in [ben, cy, dan] { try await befriend(friend, ana) }

        let id = try await ana.moments.post("Lake at dawn", attachments: [], to: .friends([ben.peer.person, cy.peer.person]))
        try await until(.seconds(30)) { try await ben.moment(id) != nil }
        try await ben.moments.comment("Beautiful", on: id)
        try await ben.moments.setLiked(true, id)
        try await until(.seconds(30)) { try await cy.moment(id).map { $0.comments.map(\.text) == ["Beautiful"] && $0.likes == [ben.peer.person] } ?? false }
        try await Task.sleep(for: .seconds(1))
        #expect(try await dan.feed().isEmpty)

        for node in [ana, ben, cy, dan] { await node.close() }
        await boards.stop()
        await net.stop()
    }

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
        try await ana.conversations.markRead(in: scope)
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
