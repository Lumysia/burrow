import BurrowChats
import BurrowCore
import BurrowSync
import Foundation

package protocol ChatHolder: WorldModule {
    var chat: ChatModule { get }
}

package struct ChatModule: ChatHolder {
    package static let schemas = [ChatProjection.schema, ChatProjection.keptSchema, MomentProjection.schema, FileService.schema, GroupBook.schema]

    package let chats: Chats
    package let conversations: ConversationsArea
    package let fileService: FileService
    package let files: FilesArea
    package let groupService: GroupService
    package let groups: GroupsArea
    package let moments: MomentsArea
    package let engine: SyncEngine
    package let folder: URL

    package var chat: ChatModule { self }

    package init(_ parts: NodeParts) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "burrow-chats-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "app"), withIntermediateDirectories: true)
        fileService = FileService(me: parts.local.peer, store: parts.store, membership: parts.membership, network: parts.router.network(for: [FileFrame.channel]), roots: ["app": folder.appending(path: "app")], storage: folder.appending(path: "burrow"), now: parts.now)
        let (history, list) = await MainActor.run { (HistoryStatus(), ChatList(directory: parts.directory)) }
        let book = try GroupBook(me: parts.local.peer.person, store: parts.store)
        parts.membership.roster.attach(book)
        await parts.engine.project(into: book)
        groupService = GroupService(me: parts.local.peer, engine: parts.engine, people: parts.people, files: fileService, book: book, membership: parts.membership, hub: parts.hub, directory: parts.directory)
        await parts.addresses.attach(groups: groupService)
        chats = Chats(me: parts.local.peer, engine: parts.engine, store: parts.store, membership: parts.membership, files: fileService, groups: groupService, hub: parts.hub, list: list, history: history, now: parts.now)
        await parts.engine.project(into: chats.projection)
        await parts.engine.project(into: chats.momentProjection)
        try await parts.engine.rebuild()
        conversations = ConversationsArea(chats: chats)
        files = FilesArea(service: fileService)
        groups = GroupsArea(service: groupService)
        moments = MomentsArea(chats: chats, feed: await chats.momentFeed())
        engine = parts.engine
        self.folder = folder.appending(path: "app")
    }

    package func start() async throws {
        try await groupService.start()
        try await chats.start()
        await fileService.start(membershipChanges: await engine.membershipChanges())
        await engine.catchUp()
    }

    package func close() async {
        await chats.close()
        await fileService.close()
        await groupService.close()
    }

    package func messages(_ scope: Scope) async throws -> [Message] {
        let view = await conversations.open(scope)
        try await view.loadOlder()
        return await MainActor.run { view.messages }
    }

    package func message(_ id: MessageID) async throws -> Message? {
        try await messages(id.scope).first { $0.id == id }
    }
}

extension World.Node {
    package var chat: ChatModule { (module as! any ChatHolder).chat }
}
