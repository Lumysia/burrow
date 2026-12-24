import BurrowCore
@testable import BurrowChats
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import GRDB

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

    func payloads(of kind: KindDescriptor) async throws -> [AppPayload] {
        try await engine.database { db in
            try Data.fetchAll(db, sql: "SELECT signed FROM sync_entries").compactMap { bytes -> AppPayload? in
                guard let signed = try? Wire.decode(SignedEntry.self, from: bytes, limit: SignedEntry.maximumBytes), case .message(let payload) = signed.decoded()?.content else { return nil }
                return payload
            }
        }.filter { $0.kind == kind.name }
    }

    func whileUnreadable(_ table: String, _ act: () async -> Void) async throws {
        try await fileService.store.write { db in try db.execute(sql: "ALTER TABLE \(table) RENAME TO unreadable") }
        await act()
        try await fileService.store.write { db in try db.execute(sql: "ALTER TABLE unreadable RENAME TO \(table)") }
    }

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

extension World.Node {
    func groupFromBefore(named name: String, saying text: String) async throws -> GroupID {
        let salt = Data(repeating: 5, count: 16)
        let id = try GroupID(bytes: Suite.one.digest(.groupID, peer.person.bytes, salt).bytes)
        let create = GroupChange(parents: [], operation: .create(salt: salt, name: name, members: []))
        _ = try await engine.append(try ChatKinds.payload(GroupBook.invite, GroupInvite(group: id, creator: nil)), to: .own(peer.person))
        _ = try await engine.append(AppPayload(kind: GroupBook.change.name, version: 1, bytes: try Wire.encode(create)), to: .roster(id))
        _ = try await engine.append(try ChatKinds.payload(ChatKinds.message, ChatMessage(content: .text(text), attachments: [], replyTo: nil)), to: .group(id))
        return id
    }
}
