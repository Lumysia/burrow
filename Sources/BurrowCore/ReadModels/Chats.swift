import Foundation
import Observation

public struct ConversationSummary: Hashable, Sendable {
    public let scope: Scope
    public var last: Message?
    public var unread: Int
    public var isHidden: Bool

    public init(scope: Scope, last: Message?, unread: Int, isHidden: Bool = false) {
        self.scope = scope
        self.last = last
        self.unread = unread
        self.isHidden = isHidden
    }
}

public enum ChatTitle: Hashable, Sendable {
    case saved
    case person(PersonName)
    case group(String)
    case leftGroup(String)
    case unknownGroup
}

public struct ChatListItem: Identifiable, Hashable, Sendable {
    public let id: Scope
    public let title: ChatTitle
    public let last: Message?
    public let lastSender: PersonName?
    public let unread: Int
    public let isMuted: Bool
}

@MainActor
@Observable
public final class ChatList {
    public let directory: FriendDirectory
    public private(set) var summaries: [Scope: ConversationSummary] = [:]

    package init(directory: FriendDirectory) {
        self.directory = directory
    }

    package func update(_ summary: ConversationSummary) {
        summaries[summary.scope] = summary
    }

    package func forget(_ scope: Scope) {
        summaries[scope] = nil
    }

    public var items: [ChatListItem] {
        let groupScopes = directory.groups.values.filter(\.isListed).map { Scope.group($0.id) }
        let scopes = Set(summaries.keys).union(groupScopes).filter(isListed)
        return scopes.map(item).sorted { lhs, rhs in
            if (lhs.id == .own) != (rhs.id == .own) { return lhs.id == .own }
            return (lhs.last?.sentAt ?? .distantPast) > (rhs.last?.sentAt ?? .distantPast)
        }
    }

    public var unreadTotal: Int {
        items.filter { !$0.isMuted }.reduce(0) { $0 + $1.unread }
    }

    public func title(of scope: Scope) -> ChatTitle {
        switch scope {
        case .own:
            return .saved
        case .pair(let person):
            return .person(directory.name(of: person))
        case .group(let id):
            guard let group = directory.groups[id] else { return .unknownGroup }
            return group.isListed ? .group(group.name) : .leftGroup(group.name)
        }
    }

    private func isListed(_ scope: Scope) -> Bool {
        let summary = summaries[scope]
        if summary?.isHidden == true { return false }
        switch scope {
        case .own, .pair: return summary?.last != nil
        case .group(let id): return directory.groups[id]?.isListed == true
        }
    }

    private func item(_ scope: Scope) -> ChatListItem {
        let summary = summaries[scope]
        let last = summary?.last
        let showsSender: Bool = if case .group = scope { true } else { false }
        return ChatListItem(
            id: scope,
            title: title(of: scope),
            last: last,
            lastSender: showsSender ? last.map { directory.name(of: $0.sender) } : nil,
            unread: summary?.unread ?? 0,
            isMuted: directory.isMuted(scope)
        )
    }
}

package struct MessagePage: Sendable {
    package let messages: [Message]
    package let hasOlder: Bool

    package init(messages: [Message], hasOlder: Bool) {
        self.messages = messages
        self.hasOlder = hasOlder
    }
}

@MainActor
@Observable
public final class ConversationView {
    package typealias PageLoader = @Sendable (_ before: Message?, _ limit: Int) async throws(BurrowError) -> MessagePage
    static let pageSize = 50

    public let scope: Scope
    public private(set) var messages: [Message] = []
    public private(set) var hasOlder = true
    public private(set) var isLoadingOlder = false
    @ObservationIgnored private var oldestPaged: Message?
    @ObservationIgnored private var forgotten: Set<MessageID> = []
    @ObservationIgnored private var changes = PageChanges<Message>()
    @ObservationIgnored private var isPageOutdated = false
    private let list: ChatList
    private let history: HistoryStatus
    @ObservationIgnored private let refresh: @Sendable () async -> Void
    @ObservationIgnored private let loadPage: PageLoader

    package init(scope: Scope, list: ChatList, history: HistoryStatus, refresh: @escaping @Sendable () async -> Void = {}, loadPage: @escaping PageLoader) {
        self.scope = scope
        self.list = list
        self.history = history
        self.refresh = refresh
        self.loadPage = loadPage
    }

    public var title: ChatTitle { list.title(of: scope) }

    public var backfill: BackfillState { history.state(of: scope) }

    public func senderName(of message: Message) -> PersonName {
        list.directory.name(of: message.sender)
    }

    public func loadOlder() async throws(BurrowError) {
        guard hasOlder, !isLoadingOlder else { return }
        isLoadingOlder = true
        defer { isLoadingOlder = false }
        isPageOutdated = false
        changes.begin()
        let page = try await loadPage(oldestPaged, Self.pageSize)
        hasOlder = page.hasOlder
        oldestPaged = page.messages.min(by: Message.chronological) ?? oldestPaged
        merge(changes.applied(to: page.messages, reaching: isInReach))
        if isPageOutdated { await refresh() }
    }

    package func messagesToRefresh() -> [Message] {
        isPageOutdated = isLoadingOlder
        return messages
    }

    package func apply(_ message: Message) {
        if isLoadingOlder { changes.note(message) }
        if isInReach(message) { merge([message]) }
    }

    private func isInReach(_ message: Message) -> Bool {
        guard hasOlder, let oldestPaged else { return true }
        return !Message.chronological(message, oldestPaged)
    }

    package func forget(_ message: MessageID) {
        forgotten.insert(message)
        messages.removeAll { $0.id == message }
    }

    private func merge(_ incoming: [Message]) {
        var byID = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for message in incoming where !forgotten.contains(message.id) { byID[message.id] = message }
        messages = byID.values.sorted(by: Message.chronological)
    }
}

extension Message {
    static func chronological(_ lhs: Message, _ rhs: Message) -> Bool {
        if lhs.sentAt != rhs.sentAt { return lhs.sentAt < rhs.sentAt }
        if lhs.id.author != rhs.id.author { return lhs.id.author < rhs.id.author }
        return lhs.id.sequence < rhs.id.sequence
    }
}
