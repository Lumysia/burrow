import BurrowCore
@testable import BurrowChats
@testable import BurrowSync
import BurrowTestWorld
import Foundation

func chatsWorld(live: Bool = false) -> World {
    World(live: live, schemas: ChatModule.schemas) { try await ChatModule($0) }
}

extension World.Node {
    var chats: Chats { chat.chats }
    var conversations: ConversationsArea { chat.conversations }
    var files: FilesArea { chat.files }
    var fileService: FileService { chat.fileService }
    var groups: GroupsArea { chat.groups }
    var moments: MomentsArea { chat.moments }
    var folder: URL { chat.folder }

    func items() async -> [ChatListItem] {
        await MainActor.run { conversations.list.items }
    }

    func item(_ scope: Scope) async -> ChatListItem? {
        await items().first { $0.id == scope }
    }

    func messages(_ scope: Scope) async throws -> [Message] {
        try await chat.messages(scope)
    }

    func feed() async throws -> [Moment] {
        let feed = moments.feed
        try await feed.loadOlder()
        return await MainActor.run { feed.moments }
    }

    func moment(_ id: MomentID) async throws -> Moment? {
        try await feed().first { $0.id == id }
    }

    func message(_ id: MessageID) async throws -> Message? {
        try await chat.message(id)
    }
}
