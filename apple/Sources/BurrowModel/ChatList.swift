import Foundation
import BurrowKit

public enum ChatTitle: Equatable, Sendable {
    case savedMessages
    case group(String)
    case groupNotHere
    case person(String)
    case stranger(code: String)
}

extension Friends {
    public static let groupConversationPrefix = "group-"

    public var listedChats: [ChatConversation] {
        let saved = chatList.filter { isSavedMessages($0.person) && $0.last != nil }
        return saved + chatList.filter { chat in
            if isSavedMessages(chat.person) { return false }
            if let group = group(chat.person) { return group.role != nil }
            return chat.last != nil
        }
    }

    public func chatTitle(of conversation: String) -> ChatTitle {
        if isSavedMessages(conversation) { return .savedMessages }
        if let group = group(conversation) { return .group(group.name) }
        if conversation.hasPrefix(Self.groupConversationPrefix) { return .groupNotHere }
        if let person = person(conversation) { return .person(person.displayName) }
        let code = (try? personFriendCode(id: conversation)).map { String($0.prefix(9)) } ?? String(conversation.prefix(8))
        return .stranger(code: code)
    }
}
