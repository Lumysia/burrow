import BurrowCore
@testable import BurrowChats
@testable import BurrowFriends
import BurrowNetwork
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(3)))
struct NetworkChatTests {
    let world = ChatsWorld(live: true)

    @Test
    func friendsChatOverRealLinksWithDeliveryAndReceipts() async throws {
        let net = try await TestNetwork.start()
        let boards = try await TestBoards.start()
        func live() async throws -> Live {
            Live(boards: try await Boards.start(boards.settings(only: [.nostr]))) { local, directory, addresses in
                try await net.device(local, directory: directory, addresses: addresses).network
            }
        }
        let ana = try await world.person(named: "Ana", live: try await live())
        let ben = try await world.person(named: "Ben", live: try await live())
        let anaFriends = FriendsArea(circle: ana.circle, talk: ana.talk, addresses: ana.addresses)
        let benFriends = FriendsArea(circle: ben.circle, talk: ben.talk, addresses: ben.addresses)
        let invite = try await anaFriends.makeInvite(uses: 1, validFor: .seconds(3600))
        try await benFriends.sendRequest(to: try await benFriends.lookUp(invite: invite.link))
        #expect(try await eventually(.seconds(30)) { ana.circle.state.stage(of: ben.peer.person) == .received })
        try await anaFriends.accept(ben.peer.person)
        #expect(try await eventually(.seconds(30)) { await ben.chats.canWrite(.init(.pair(ana.peer.person), me: ben.peer.person)) })

        let id = try await ben.area.send(Draft(.text("rooftop at eight?")), to: .pair(ana.peer.person))
        let scope = Scope.pair(ben.peer.person)
        #expect(try await eventually(.seconds(30)) { await ana.item(scope)?.unread == 1 })
        #expect(try await eventually(.seconds(30)) { try await ben.message(id)?.status == .delivered })
        let theirs = MessageID(scope: scope, author: id.author, sequence: id.sequence)
        try await ana.area.markRead([theirs])
        #expect(try await eventually(.seconds(30)) { try await ben.message(id)?.status == .read })

        await ana.close()
        await ben.close()
        await boards.stop()
        await net.stop()
    }
}
