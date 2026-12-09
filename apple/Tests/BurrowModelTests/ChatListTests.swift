import Foundation
import XCTest
@testable import BurrowModel
import BurrowKit

@MainActor
final class ChatListTests: XCTestCase {
    private func message(_ author: String) -> ChatMessage {
        ChatMessage(id: author, seq: 1, author: author, mine: author == "me", sent: Date(), text: "hi")
    }

    func testTheListShowsChatsWorthOpeningAndNameEveryOne() {
        let friends = Friends(look: .test, showing: Person(id: "me", username: "Me"), list: FriendList(friends: [Person(id: "ana", username: "Ana")]))
        friends.showSample(chats: [:], conversations: [
            ChatConversation(person: "ana", unread: 0, last: message("ana"), muted: false),
            ChatConversation(person: "zed", unread: 0, last: nil, muted: false),
            ChatConversation(person: "group-gone", unread: 0, last: nil, muted: false),
            ChatConversation(person: "group-new", unread: 0, last: nil, muted: false),
            ChatConversation(person: "group-waiting", unread: 0, last: message("ana"), muted: false),
            ChatConversation(person: "group-left", unread: 0, last: message("ana"), muted: false),
            ChatConversation(person: "me", unread: 0, last: message("me"), muted: false)
        ], groups: [ChatGroup(id: "new", conversation: "group-new", name: "Book club", role: .member, members: 2),
                    ChatGroup(id: "left", conversation: "group-left", name: "Old club", role: nil, members: 2)])
        XCTAssertEqual(friends.listedChats.map(\.person), ["me", "ana", "group-new", "group-waiting"],
                       "saved messages first; no empty chats with people or unknown groups; no groups the person left")
        XCTAssertEqual(friends.chatTitle(of: "me"), .savedMessages)
        XCTAssertEqual(friends.chatTitle(of: "group-new"), .group("Book club"))
        XCTAssertEqual(friends.chatTitle(of: "group-waiting"), .groupNotHere)
        XCTAssertEqual(friends.chatTitle(of: "ana"), .person("Ana"))
        guard case .stranger = friends.chatTitle(of: "zed") else { return XCTFail("someone unknown is named by code, never anonymous") }
    }
}
