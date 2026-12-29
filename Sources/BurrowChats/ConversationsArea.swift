import BurrowCore
import Foundation

package final class ConversationsArea: Conversations {
    package let list: ChatList
    let chats: Chats

    package init(chats: Chats) {
        list = chats.list
        self.chats = chats
    }

    package func open(_ scope: Scope) async -> ConversationView { await chats.open(scope) }
    package func messages(of kinds: Set<KindName>, in scope: Scope, newest limit: Int?) async throws(BurrowError) -> [Message] { try await chats.messages(of: kinds, in: scope, newest: limit) }
    package func unsent() async throws(BurrowError) -> [MessageID] { try await chats.unsent() }
    package func send(_ draft: Draft, to scope: Scope) async throws(BurrowError) -> MessageID { try await chats.send(draft, to: scope) }
    package func edit(_ message: MessageID, to content: MessageContent) async throws(BurrowError) { try await chats.edit(message, to: content) }
    package func retract(_ message: MessageID) async throws(BurrowError) { try await chats.retract(message) }
    package func deleteForMe(_ message: MessageID) async throws(BurrowError) { try await chats.deleteForMe(message) }
    package func clear(_ scope: Scope) async throws(BurrowError) { try await chats.clear(scope) }
    package func hide(_ scope: Scope) async throws(BurrowError) { try await chats.hide(scope) }
    package func markRead(in scope: Scope) async throws(BurrowError) { try await chats.markRead(in: scope) }
    package func search(_ text: String, in scope: Scope?) async throws(BurrowError) -> [Message] { try await chats.search(text, in: scope) }
    package func setReadReceipts(_ enabled: Bool) async throws(BurrowError) { try await chats.setReadReceipts(enabled) }
}
