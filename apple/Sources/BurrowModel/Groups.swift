import Foundation
import BurrowKit

public struct ChatGroup: Equatable, Hashable, Sendable, Identifiable {
    public enum Role: Int, Comparable, Sendable {
        case reader, member, inviter, admin

        public static func < (a: Role, b: Role) -> Bool { a.rawValue < b.rawValue }

        init(_ role: BurrowKit.Role) {
            switch role {
            case .reader: self = .reader
            case .member: self = .member
            case .inviter: self = .inviter
            case .admin: self = .admin
            }
        }

        var burrow: BurrowKit.Role {
            switch self {
            case .reader: .reader
            case .member: .member
            case .inviter: .inviter
            case .admin: .admin
            }
        }
    }

    public var id: String
    public var conversation: String
    public var name: String
    public var role: Role?
    public var members: Int

    public init(id: String, conversation: String, name: String, role: Role?, members: Int) {
        self.id = id
        self.conversation = conversation
        self.name = name
        self.role = role
        self.members = members
    }

    public var canAdd: Bool { (role ?? .reader) >= .inviter }
    public var canManage: Bool { role == .admin }
    public var canWrite: Bool { (role ?? .reader) >= .member }
}

public struct ChatGroupMember: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { person }
    public var person: String
    public var role: ChatGroup.Role
    public var friend: Bool

    public init(person: String, role: ChatGroup.Role, friend: Bool) {
        self.person = person
        self.role = role
        self.friend = friend
    }
}

public struct FriendsDirectory: Equatable, Sendable {
    public var requests: [Person]
    public var online: [Person]
    public var offline: [Person]
    public var groups: [ChatGroup]

    init(list: FriendList, groups: [ChatGroup], chats: [ChatConversation]) {
        let latest = Dictionary(chats.map { ($0.person, $0.last?.sent ?? .distantPast) }, uniquingKeysWith: max)
        func order(_ a: Person, _ b: Person) -> Bool {
            if a.status != b.status { return a.status > b.status }
            let la = latest[a.id] ?? .distantPast, lb = latest[b.id] ?? .distantPast
            if la != lb { return la > lb }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
        requests = list.requests
        online = list.friends.filter { $0.status != .offline }.sorted(by: order)
        offline = list.friends.filter { $0.status == .offline }.sorted(by: order)
        self.groups = groups.filter { $0.role != nil }.sorted {
            let la = latest[$0.conversation] ?? .distantPast, lb = latest[$1.conversation] ?? .distantPast
            return la != lb ? la > lb : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

extension Friends {
    public var directory: FriendsDirectory { FriendsDirectory(list: list, groups: groups, chats: chatList) }

    public func group(_ conversation: String) -> ChatGroup? { groups.first { $0.conversation == conversation || $0.id == conversation } }

    public func loadGroups() async {
        guard let burrow else { return }
        groups = await burrow.groups().map {
            ChatGroup(id: $0.group, conversation: $0.conversation, name: $0.name, role: $0.role.map(ChatGroup.Role.init),
                      members: Int($0.members))
        }
    }

    public func members(of group: ChatGroup) async -> [ChatGroupMember] {
        guard let burrow, let members = try? await burrow.groupMembers(group: group.id) else { return [] }
        return members.map { ChatGroupMember(person: $0.person, role: ChatGroup.Role($0.role), friend: $0.friend) }
            .sorted { $0.role != $1.role ? $0.role > $1.role : $0.person < $1.person }
    }

    @discardableResult
    public func createGroup(name: String, people: [String]) async -> ChatGroup? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let burrow, !name.isEmpty else { return nil }
        var made: ChatGroup?
        await chatWork {
            let info = try await burrow.createGroup(name: name, members: people)
            made = ChatGroup(id: info.group, conversation: info.conversation, name: info.name,
                             role: info.role.map(ChatGroup.Role.init), members: Int(info.members))
        }
        await loadGroups()
        await loadConversations()
        return made
    }

    public func add(_ person: String, to group: ChatGroup, as role: ChatGroup.Role = .member) async {
        guard let burrow else { return }
        await chatWork { try await burrow.addToGroup(group: group.id, person: person, role: role.burrow) }
        await loadGroups()
    }

    public func remove(_ person: String, from group: ChatGroup) async {
        guard let burrow else { return }
        await chatWork { try await burrow.removeFromGroup(group: group.id, person: person) }
        await loadGroups()
    }

    public func setRole(_ role: ChatGroup.Role, of person: String, in group: ChatGroup) async {
        guard let burrow else { return }
        await chatWork { try await burrow.setGroupRole(group: group.id, person: person, role: role.burrow) }
        await loadGroups()
    }

    public func rename(_ group: ChatGroup, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let burrow, !name.isEmpty else { return }
        await chatWork { try await burrow.renameGroup(group: group.id, name: name) }
        await loadGroups()
    }

    public func leave(_ group: ChatGroup) async {
        guard let burrow else { return }
        await chatWork { try await burrow.leaveGroup(group: group.id) }
        closeChat(with: group.conversation)
        await loadGroups()
        await loadConversations()
    }

    func deliver(_ text: String, attachments: [Attachment], to conversation: String, replyTo: String?) async throws -> InboxEntry {
        guard let burrow else { throw CancellationError() }
        let reply = replyTo.flatMap(Self.bytes(hex:))
        if let group = group(conversation) {
            return try await burrow.sendToGroup(group: group.id, text: text, attachments: attachments, replyTo: reply)
        }
        return try await burrow.send(person: conversation, text: text, attachments: attachments, replyTo: reply)
    }

    func groupChanged() {
        Task {
            await loadGroups()
            await loadConversations()
        }
    }
}
