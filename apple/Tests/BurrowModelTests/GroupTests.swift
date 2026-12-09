import Foundation
import XCTest
@testable import BurrowModel
import BurrowKit

final class GroupTests: XCTestCase {
    private func friend(_ id: String, _ presence: Presence) -> Person {
        Person(id: id, username: id, name: id.capitalized, presence: presence)
    }

    private func chat(_ person: String, at seconds: TimeInterval) -> ChatConversation {
        ChatConversation(person: person, unread: 0, last: ChatMessage(id: person, seq: 1, author: person, mine: false,
                                                                      sent: Date(timeIntervalSince1970: seconds), text: "hi"), muted: false)
    }

    func testFriendsListPlayingThenOnlineThenOfflineAndEveryGroupStillIn() {
        let list = FriendList(friends: [friend("ana", .online), friend("bo", .offline), friend("cy", .playing(titleId: 1, game: "", room: nil)), friend("di", .online)],
                              requests: [friend("eve", .online)])
        let groups = [ChatGroup(id: "g1", conversation: "c1", name: "Kart", role: .member, members: 3),
                      ChatGroup(id: "g2", conversation: "c2", name: "Old", role: nil, members: 2),
                      ChatGroup(id: "g3", conversation: "c3", name: "Animal", role: .admin, members: 4)]
        let directory = FriendsDirectory(list: list, groups: groups, chats: [chat("di", at: 20), chat("c1", at: 30)])
        XCTAssertEqual(directory.requests.map(\.username), ["eve"])
        XCTAssertEqual(directory.online.map(\.username), ["cy", "di", "ana"], "playing first, then the latest conversation, then by name")
        XCTAssertEqual(directory.offline.map(\.username), ["bo"])
        XCTAssertEqual(directory.groups.map(\.name), ["Kart", "Animal"], "a group the player left is gone")
    }

    @MainActor func testAGroupMessageTurnsDeliveredWhenMembersHoldIt() {
        let friends = Friends(showing: Person(id: "me", username: "me"))
        let mine = ChatMessage(id: "0102", seq: 1, author: "me", mine: true, sent: Date(), text: "hi", delivered: false)
        friends.chats["group-abc"] = [mine]
        friends.chatList = [ChatConversation(person: "group-abc", unread: 0, last: mine, muted: false)]
        friends.chatDelivered(to: "group-abc", ids: [Data([1, 2])])
        XCTAssertEqual(friends.chats["group-abc"]?.first?.delivered, true)
        XCTAssertEqual(friends.chatList.first?.last?.delivered, true, "the list's preview too")
    }

    func testWhatARoleMayDo() {
        let group = ChatGroup(id: "g", conversation: "c", name: "g", role: .inviter, members: 2)
        XCTAssertTrue(group.canAdd)
        XCTAssertFalse(group.canManage)
        XCTAssertTrue(group.canWrite)
        XCTAssertFalse(ChatGroup(id: "g", conversation: "c", name: "g", role: nil, members: 2).canWrite)
    }
}
