import BurrowCore
@testable import BurrowChats
@testable import BurrowSync
import BurrowTestWorld
import Foundation

struct ChatModule: WorldModule {
    let chats: Chats
    let conversations: ConversationsArea
    let fileService: FileService
    let files: FilesArea
    let groupService: GroupService
    let groups: GroupsArea
    let moments: MomentsArea
    let engine: SyncEngine
    let folder: URL

    func start() async throws {
        try await groupService.start()
        try await chats.start()
        await fileService.start()
        await engine.catchUp()
    }

    func close() async {
        await chats.close()
        await fileService.close()
        await groupService.close()
    }
}

func chatsWorld(live: Bool = false) -> World {
    World(live: live, schemas: [ChatProjection.schema, MomentProjection.schema, FileService.schema, GroupBook.schema]) { parts in
        let folder = FileManager.default.temporaryDirectory.appending(path: "burrow-chats-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "app"), withIntermediateDirectories: true)
        let fileService = FileService(me: parts.local.peer, store: parts.store, membership: parts.membership, network: parts.router.network(for: [FileFrame.channel]), roots: ["app": folder.appending(path: "app")], storage: folder.appending(path: "burrow"), now: parts.now)
        let (history, list) = await MainActor.run { (HistoryStatus(), ChatList(directory: parts.directory)) }
        let book = try GroupBook(me: parts.local.peer.person, store: parts.store)
        parts.membership.roster.attach(book)
        await parts.engine.project(into: book)
        let groupService = GroupService(me: parts.local.peer, engine: parts.engine, people: parts.people, book: book, membership: parts.membership, hub: parts.hub, directory: parts.directory)
        await parts.addresses.attach(groups: groupService)
        let chats = Chats(me: parts.local.peer, engine: parts.engine, store: parts.store, membership: parts.membership, files: fileService, groups: groupService, hub: parts.hub, list: list, history: history, now: parts.now)
        await parts.engine.project(into: chats.projection)
        await parts.engine.project(into: chats.momentProjection)
        return ChatModule(chats: chats, conversations: ConversationsArea(chats: chats), fileService: fileService, files: FilesArea(service: fileService), groupService: groupService, groups: GroupsArea(service: groupService), moments: MomentsArea(chats: chats, feed: await chats.momentFeed()), engine: parts.engine, folder: folder.appending(path: "app"))
    }
}

extension World.Node {
    var chat: ChatModule { module as! ChatModule }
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
        let view = await conversations.open(scope)
        try await view.loadOlder()
        return await MainActor.run { view.messages }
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
        try await messages(id.scope).first { $0.id == id }
    }
}
