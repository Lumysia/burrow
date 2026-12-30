import BurrowCore
import BurrowSync
import Foundation
import GRDB

package actor Chats {
    let me: PeerDevice
    let engine: SyncEngine
    let store: Store
    let membership: any Membership
    let files: FileService
    let groups: GroupService
    package nonisolated let projection: ChatProjection
    package nonisolated let momentProjection: MomentProjection
    let hub: EventHub
    package nonisolated let list: ChatList
    let history: HistoryStatus
    let now: @Sendable () -> UInt64
    var views: [Scope: ConversationView] = [:]
    private var summaries: [LogScope: (last: Task<Void, Never>, isWaiting: Bool)] = [:]
    var feed: MomentFeed?
    var readReceipts = true
    var held: [HeldMark: UInt64] = [:]
    var noted: [LogKey: UInt64] = [:]
    var toldComments: Set<CommentID> = []
    private var watchers: [Task<Void, Never>] = []

    package init(me: PeerDevice, engine: SyncEngine, store: Store, membership: any Membership, files: FileService, groups: GroupService, hub: EventHub, list: ChatList, history: HistoryStatus, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.engine = engine
        self.store = store
        self.membership = membership
        self.files = files
        self.groups = groups
        self.hub = hub
        self.list = list
        self.history = history
        self.now = now
        projection = ChatProjection(me: me.person, groups: groups.book, files: files.scopes)
        momentProjection = MomentProjection(groups: groups.book, files: files.scopes)
    }

    package func start() async throws(BurrowError) {
        try await engine.register(ChatKinds.all + MomentKinds.all)
        try forgetExpiredMoments()
        for kind in ChatKinds.marks {
            await reconcile(kind, try await engine.state(of: kind.name))
        }
        let messages = await engine.messages()
        let holdings = projection.holdings
        let regroupings = projection.regroupings
        var tasks = [
            Task { [weak self] in
                for await message in messages { await self?.take(message) }
            },
            Task { [weak self] in
                for await scope in holdings { await self?.refresh(scope) }
            },
            Task { [weak self] in
                for await _ in regroupings { await self?.regroup() }
            },
        ]
        let sharing = engine.changes(ofOthers: ChatKinds.receiptSharing.name)
        let regrouped = await engine.membershipChanges()
        tasks += [
            Task { [weak self] in
                for await person in sharing { await self?.refresh(sharedWith: person) }
            },
            Task { [weak self] in
                for await _ in regrouped { await self?.refreshGroups() }
            },
        ]
        for kind in ChatKinds.marks {
            let changes = engine.changes(of: kind.name)
            tasks.append(Task { [weak self] in
                for await state in changes { await self?.reconcile(kind, state) }
            })
        }
        watchers = tasks
        for scope in storedScopes() { await refresh(scope) }
        await copyAllOwed()
    }

    private func storedScopes() -> [LogScope] {
        let keys = (try? read { db in try Data.fetchAll(db, sql: "SELECT DISTINCT scope FROM chat_messages UNION SELECT scope FROM chat_cutoffs") }) ?? []
        return keys.compactMap { try? Wire.decode(LogScope.self, from: $0, limit: 1024) }
    }

    private func regroup() async {
        for scope in storedScopes() { await showGone(in: scope) }
    }

    package func close() {
        for watcher in watchers { watcher.cancel() }
        watchers = []
    }

    func read<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        try store.reading(body)
    }

    func write<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        try store.writing(body)
    }

    func visible(_ scope: LogScope) -> Scope? {
        scope.scope(for: me.person)
    }

    func canWrite(_ scope: LogScope) async -> Bool {
        await membership.scopes().contains(scope)
    }

    func mayPost(_ scope: LogScope) async throws(BurrowError) -> Bool {
        guard case .group(let group) = scope else { return await canWrite(scope) }
        guard (await groups.role(in: group) ?? .reader) >= .member else { return false }
        try await groups.settle(group)
        return true
    }

    private func take(_ logged: LoggedMessage) async {
        switch logged.payload.kind {
        case ChatKinds.message.name:
            await announce(logged.dot, in: logged.scope, live: logged.arrival == .live)
        case ChatKinds.change.name:
            guard let change = ChatKinds.decoded(ChatChange.self, logged.payload, ChatKinds.change),
                  let stored = try? read({ db in try StoredMessage.fetch(logged.scope, change.target, db) })
            else { return }
            let message = await show([stored], in: logged.scope)[0]
            hub.publish(.messageChanged(message))
        case ChatKinds.receipt.name:
            await refresh(logged.scope)
        default:
            await takeMoment(logged)
        }
    }

    func announce(_ dot: Dot, in scope: LogScope, live: Bool) async {
        guard let visible = visible(scope), let stored = try? read({ db in try StoredMessage.fetch(scope, dot, db) }) else { return }
        let message = await show([stored], in: scope)[0]
        guard dot.device != me.device, !stored.isGone else { return }
        if stored.forApp { return hub.publish(.appMessageReceived(message, isFromMe: stored.mine)) }
        guard live else { return }
        if stored.note == .replacedNote { return hub.publish(.messageChanged(message)) }
        let muted = await MainActor.run { list.directory.isMuted(visible) }
        hub.publish(.messageReceived(message, isMuted: muted, isFromMe: stored.mine))
    }

    package func receiveNote(in scope: LogScope, dot: Dot, time: HybridTime, payload: AppPayload?) async -> Bool {
        guard case .pair(let other) = visible(scope),
              await membership.devices(in: scope).contains(where: { $0.peer.device == dot.device && $0.peer.person == other && $0.isActive })
        else { return false }
        let chat = payload.flatMap { ChatKinds.decoded(ChatMessage.self, $0, ChatKinds.message) }
        guard payload == nil || chat != nil else { return false }
        let time = time.shown(at: now())
        let key: StatementArguments = [scope.key, dot.device.bytes, Int64(dot.sequence)]
        let taken: NoteTaken
        do {
            taken = try write { db -> NoteTaken in
                let stored = try StoredMessage.fetch(scope, dot, db)
                if let stored, stored.note != .note { return .held }
                guard let chat else {
                    guard stored != nil else { return .held }
                    try db.execute(sql: "DELETE FROM chat_messages WHERE scope = ? AND author = ? AND sequence = ?", arguments: key)
                    try projection.keepNote(nil, scope: scope, dot: dot, sender: other, time: time, db)
                    try projection.reindex(scope, dot, db)
                    return .withdrawn
                }
                guard let stored else {
                    try projection.insert(chat, scope: scope, dot: dot, sender: other, time: time, live: true, note: .note, db)
                    return .added
                }
                guard stored.chat != chat else { return .held }
                try db.execute(sql: "UPDATE chat_messages SET body = ? WHERE scope = ? AND author = ? AND sequence = ?", arguments: [try Wire.encode(chat)] + key)
                try projection.keepNote(chat, scope: scope, dot: dot, sender: other, time: time, db)
                try projection.reindex(scope, dot, db)
                return .changed
            }
        } catch {
            return false
        }
        switch taken {
        case .held: break
        case .added: await announce(dot, in: scope, live: true)
        case .changed:
            if let stored = try? read({ db in try StoredMessage.fetch(scope, dot, db) }) { hub.publish(.messageChanged(await show([stored], in: scope)[0])) }
        case .withdrawn: await refresh(scope)
        }
        return true
    }

    @discardableResult
    func show(_ rows: [StoredMessage], in scope: LogScope) async -> [Message] {
        let messages = await built(rows)
        if let visible = visible(scope), let view = views[visible] {
            let gone = Set(zip(rows, messages).filter { row, _ in row.isGone || row.cleared || row.forApp }.map(\.1.id))
            await MainActor.run {
                for message in messages {
                    if gone.contains(message.id) { view.forget(message.id) } else { view.apply(message) }
                }
            }
        }
        await summarize(scope)
        return messages
    }

    func refresh(_ scope: LogScope) async {
        guard let visible = visible(scope) else { return }
        guard let view = views[visible] else { return await summarize(scope) }
        let messages = await view.messagesToRefresh()
        let ids = messages.map(\.id)
        let before = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        guard let rows = try? read({ db in try ids.compactMap { id in try StoredMessage.fetch(scope, Dot(device: id.author, sequence: id.sequence), db) } }) else { return }
        let present = Set(rows.map(\.dot))
        let missing = ids.filter { !present.contains(Dot(device: $0.author, sequence: $0.sequence)) }
        await MainActor.run { for id in missing { view.forget(id) } }
        for message in await show(rows, in: scope) where message.sender == me.person {
            if let old = before[message.id], old != message { hub.publish(.messageChanged(message)) }
        }
    }

    func summarize(_ scope: LogScope) async {
        if let summary = summaries[scope], summary.isWaiting { return await summary.last.value }
        let running = summaries[scope]?.last
        let next = Task {
            await running?.value
            summaries[scope]?.isWaiting = false
            await publishSummary(of: scope)
        }
        summaries[scope] = (next, true)
        await next.value
    }

    private func publishSummary(of scope: LogScope) async {
        guard let visible = visible(scope) else { return }
        guard let (last, unread, hidden) = try? read({ db -> (StoredMessage?, Int, Bool) in
            let last = try Row.fetchOne(db, sql: "SELECT \(StoredMessage.columns) FROM chat_messages WHERE scope = ? AND \(ChatProjection.shown) ORDER BY time DESC, author DESC, sequence DESC LIMIT 1", arguments: [scope.key])
                .flatMap { try StoredMessage(row: $0, db) }
            let unread = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chat_messages WHERE scope = ? AND \(ChatProjection.unread)", arguments: [scope.key]) ?? 0
            let shown = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM chat_messages WHERE scope = ? AND \(ChatProjection.shown) AND hidden = 0)", arguments: [scope.key]) ?? false
            return (last, unread, try Cut.fetch(.hidden, in: scope, db) != nil && !shown)
        }) else { return }
        let message = if let last { await built([last]).first } else { Message?.none }
        let summary = ConversationSummary(scope: visible, last: message, unread: unread, isHidden: hidden)
        let list = list
        await MainActor.run { list.update(summary) }
    }

    func built(_ rows: [StoredMessage]) async -> [Message] {
        var holders: [LogKey: [DeviceID: UInt64]] = [:]
        var owners: [LogScope: [DeviceID: PersonID]] = [:]
        var audiences: [LogScope: Audience] = [:]
        var messages: [Message] = []
        for row in rows {
            guard let scope = visible(row.scope) else { continue }
            var delivery: Delivery?
            var receipts = MessageReceipts()
            if row.mine {
                let key = LogKey(scope: row.scope, author: row.dot.device)
                if owners[row.scope] == nil {
                    owners[row.scope] = Dictionary(await membership.devices(in: row.scope).map { ($0.peer.device, $0.peer.person) }, uniquingKeysWith: { first, _ in first })
                }
                if holders[key] == nil { holders[key] = (try? await engine.holders(of: row.dot.device, in: row.scope)) ?? [:] }
                delivery = Self.delivery(of: row, holders: holders[key] ?? [:], owners: owners[row.scope] ?? [:], carried: carried(row), me: me.person)
                if audiences[row.scope] == nil { audiences[row.scope] = audience(of: row.scope) }
                receipts = await self.receipts(of: row, holders: holders[key] ?? [:], owners: owners[row.scope] ?? [:], audience: &audiences[row.scope, default: Audience(windows: [:])])
            }
            let retracted = row.current.content == nil
            messages.append(Message(
                id: MessageID(scope: scope, author: row.dot.device, sequence: row.dot.sequence),
                sender: row.sender,
                sentAt: Date(milliseconds: row.time),
                content: row.current.content?.content ?? .retracted,
                attachments: retracted ? [] : row.chat.attachments,
                replyTo: row.chat.replyTo.map { MessageID(scope: scope, author: $0.device, sequence: $0.sequence) },
                isEdited: row.current.isEdited,
                delivery: delivery,
                receipts: receipts,
                isRead: row.read,
                arrival: row.live ? .live : .backfill
            ))
        }
        return messages
    }

    static func delivery(of row: StoredMessage, holders: [DeviceID: UInt64], owners: [DeviceID: PersonID], carried: Delivery?, me: PersonID) -> Delivery {
        if case .own = row.scope { return .received }
        if carried == .received { return .received }
        var delivery = carried ?? .local
        for (reporter, through) in holders where through >= row.dot.sequence && reporter != row.dot.device {
            guard let owner = owners[reporter] else { continue }
            if owner != me { return .received }
            if carried == nil { delivery = .held(.ownDevice) }
        }
        return delivery
    }

    func carried(_ row: StoredMessage) -> Delivery? {
        if (noted[LogKey(scope: row.scope, author: row.dot.device)] ?? 0) >= row.dot.sequence { return .received }
        return [HeldBy.mutualFriend, .mail].first { (held[HeldMark(scope: row.scope, author: row.dot.device, heldBy: $0)] ?? 0) >= row.dot.sequence }.map(Delivery.held)
    }

    package func unsent() async throws(BurrowError) -> [MessageID] {
        try await unsent { _ in true }
    }

    package func isSending(to linked: Set<PeerDevice>) async -> Bool {
        (try? await unsent(where: linked.contains))?.isEmpty == false
    }

    private func unsent(where isReader: (PeerDevice) -> Bool) async throws(BurrowError) -> [MessageID] {
        var unsent: [MessageID] = []
        for scope in await membership.scopes() {
            guard let visible = visible(scope), visible != .own, await membership.devices(in: scope).contains(where: { $0.isActive && $0.peer.person != me.person && isReader($0.peer) }) else { continue }
            let log = LogKey(scope: scope, author: me.device)
            let holders = try await engine.holders(of: me.device, in: scope).filter { $0.key != me.device }.values
            let marks = [HeldBy.mutualFriend, .mail].compactMap { held[HeldMark(scope: scope, author: me.device, heldBy: $0)] }
            let through = (holders + marks + [noted[log] ?? 0]).max() ?? 0
            unsent += try read { db in
                try Int64.fetchAll(db, sql: "SELECT sequence FROM chat_messages WHERE scope = ? AND author = ? AND sequence > ? AND \(ChatProjection.shown) ORDER BY sequence", arguments: [scope.key, me.device.bytes, Int64(clamping: through)])
            }.map { MessageID(scope: visible, author: me.device, sequence: UInt64($0)) }
        }
        return unsent
    }

    package func open(_ scope: Scope) async -> ConversationView {
        if let view = views[scope] { return view }
        let logScope = LogScope(scope, me: me.person)
        let (list, history) = (list, history)
        let view = await MainActor.run {
            ConversationView(scope: scope, list: list, history: history, refresh: { [weak self] in await self?.refresh(logScope) }) { [weak self] before, limit throws(BurrowError) in
                guard let self else { throw .closed }
                return try await self.page(in: logScope, before: before, limit: limit)
            }
        }
        views[scope] = view
        return view
    }

    package func messages(of kinds: Set<KindName>, in scope: Scope, newest limit: Int?) async throws(BurrowError) -> [Message] {
        let rows = try read { db in
            let stored = try Row.fetchCursor(db, sql: """
                SELECT \(StoredMessage.columns) FROM chat_messages WHERE scope = ? AND gone = 0 AND (cleared = 0 OR \(ChatProjection.forApp))
                AND app_kind IN (SELECT value FROM json_each(?)) ORDER BY time DESC, author DESC, sequence DESC
                """, arguments: [LogScope(scope, me: me.person).key, String(decoding: try JSONEncoder().encode(kinds.map(\.rawValue)), as: UTF8.self)])
            var rows: [StoredMessage] = []
            while rows.count < limit ?? .max, let row = try stored.next() {
                guard let message = try StoredMessage(row: row, db), case .app(let payload) = message.current.content, kinds.contains(payload.kind) else { continue }
                rows.append(message)
            }
            return rows
        }
        return await built(rows.reversed())
    }

    func page(in scope: LogScope, before: Message?, limit: Int) async throws(BurrowError) -> MessagePage {
        let rows = try read { db -> [StoredMessage] in
            var sql = "SELECT \(StoredMessage.columns) FROM chat_messages WHERE scope = ? AND \(ChatProjection.shown)"
            var arguments: StatementArguments = [scope.key]
            if let before {
                sql += " AND (time, author, sequence) < (?, ?, ?)"
                arguments += [Int64(clamping: before.sentAt.milliseconds), before.id.author.bytes, Int64(before.id.sequence)]
            }
            sql += " ORDER BY time DESC, author DESC, sequence DESC LIMIT ?"
            arguments += [limit + 1]
            return try Row.fetchAll(db, sql: sql, arguments: arguments).compactMap { try StoredMessage(row: $0, db) }
        }
        return MessagePage(messages: await built(Array(rows.prefix(limit))), hasOlder: rows.count > limit)
    }
}

enum NoteTaken {
    case held, added, changed, withdrawn
}
