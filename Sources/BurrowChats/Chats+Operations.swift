import BurrowCore
import BurrowSync
import Foundation
import GRDB

extension Chats {
    package func send(_ draft: Draft, to scope: Scope) async throws(BurrowError) -> MessageID {
        guard let content = ChatContent(draft.content) else { throw .invalid }
        try Self.check(content)
        if let reply = draft.replyTo, reply.scope != scope { throw .invalid }
        let logScope = LogScope(scope, me: me.person)
        guard try await mayPost(logScope) else { throw .notAllowed }
        let attachments = try await attach(draft.attachments)
        let chat = ChatMessage(content: content, attachments: attachments, replyTo: draft.replyTo.map { Dot(device: $0.author, sequence: $0.sequence) })
        let dot = try await engine.append(try ChatKinds.payload(ChatKinds.message, chat), to: logScope)
        return MessageID(scope: scope, author: dot.device, sequence: dot.sequence)
    }

    func attach(_ drafts: [AttachmentDraft], limit: Int = Limits.attachments) async throws(BurrowError) -> [Attachment] {
        guard drafts.count <= limit else { throw .tooLarge(limit: limit) }
        var attachments: [Attachment] = []
        for draft in drafts {
            let file = try await files.add(draft.source, readers: .messageReaders)
            var original: FileRef?
            if let picked = draft.original { original = try await files.add(picked.source, readers: .messageReaders) }
            attachments.append(draft.attachment(file: file, original: original))
        }
        return attachments
    }

    package func edit(_ id: MessageID, to content: MessageContent) async throws(BurrowError) {
        guard let content = ChatContent(content) else { throw .invalid }
        try Self.check(content)
        try await change(id, .edit(target: Self.dot(id), content: content))
    }

    package func retract(_ id: MessageID) async throws(BurrowError) {
        try await change(id, .retract(target: Self.dot(id)))
    }

    private func change(_ id: MessageID, _ change: ChatChange) async throws(BurrowError) {
        let scope = LogScope(id.scope, me: me.person)
        guard let stored = try read({ db in try StoredMessage.fetch(scope, Self.dot(id), db) }) else { throw .notFound }
        guard stored.sender == me.person, stored.current.content != nil, try await mayPost(scope) else { throw .notAllowed }
        _ = try await engine.append(try ChatKinds.payload(ChatKinds.change, change), to: scope)
    }

    package func deleteForMe(_ id: MessageID) async throws(BurrowError) {
        let mark = MessageMark(scope: LogScope(id.scope, me: me.person), dot: Self.dot(id))
        guard try read({ db in try StoredMessage.fetch(mark.scope, mark.dot, db) }) != nil else { throw .notFound }
        try await applyMark(.insert(try Self.encoded(mark)), ChatKinds.deleted)
        await showGone(in: mark.scope)
    }

    package func clear(_ scope: Scope) async throws(BurrowError) {
        try await mark(scope, ChatKinds.cleared)
    }

    package func hide(_ scope: Scope) async throws(BurrowError) {
        try await mark(scope, ChatKinds.hidden)
    }

    private func mark(_ scope: Scope, _ kind: KindDescriptor) async throws(BurrowError) {
        let logScope = LogScope(scope, me: me.person)
        let cut: Cut = kind.name == ChatKinds.cleared.name ? .cleared : .hidden
        let cutoff = try read { db -> ChatCutoff in
            var through: [Dot] = []
            for row in try Row.fetchAll(db, sql: "SELECT author, MAX(sequence) AS sequence FROM chat_messages WHERE scope = ? AND note != \(NoteState.note.rawValue) GROUP BY author", arguments: [logScope.key]) {
                if let device = try? DeviceID(bytes: row["author"]) { through.append(Dot(device: device, sequence: UInt64(row["sequence"] as Int64))) }
            }
            var notes: [Dot] = []
            for row in try Row.fetchAll(db, sql: "SELECT author, sequence FROM chat_messages WHERE scope = ? AND note = \(NoteState.note.rawValue)", arguments: [logScope.key]) {
                if let device = try? DeviceID(bytes: row["author"]) { notes.append(Dot(device: device, sequence: UInt64(row["sequence"] as Int64))) }
            }
            return ChatCutoff(through: through, notes: notes).merged(with: try Cut.fetch(cut, in: logScope, db))
        }
        try await applyMark(.set(key: logScope.key, value: try Self.encoded(cutoff)), kind)
        await showGone(in: logScope)
    }

    package func markRead(in scope: Scope) async throws(BurrowError) {
        let logScope = LogScope(scope, me: me.person)
        let positions = try write { db -> [LogKey: (through: UInt64, raised: Bool, beyond: [Dot])] in
            let arguments: StatementArguments = [logScope.key]
            let marks = try Row.fetchAll(db, sql: "SELECT author, sequence FROM chat_messages WHERE scope = ? AND \(ChatProjection.unread)", arguments: arguments).compactMap { row in
                (try? DeviceID(bytes: row["author"])).map { Dot(device: $0, sequence: UInt64(row["sequence"] as Int64)) }
            }
            try db.execute(sql: "UPDATE chat_messages SET read = 1 WHERE scope = ? AND \(ChatProjection.unread)", arguments: arguments)
            var positions: [LogKey: (through: UInt64, raised: Bool, beyond: [Dot])] = [:]
            for author in Set(marks.map(\.device)) {
                let key = LogKey(scope: logScope, author: author)
                let arguments: StatementArguments = [key.scope.key, key.author.bytes]
                let firstUnread = try Int64.fetchOne(db, sql: "SELECT MIN(sequence) FROM chat_messages WHERE scope = ? AND author = ? AND read = 0 AND deleted = 0 AND NOT \(ChatProjection.forApp)", arguments: arguments)
                let last = try Int64.fetchOne(db, sql: "SELECT MAX(sequence) FROM chat_messages WHERE scope = ? AND author = ? AND note != \(NoteState.note.rawValue)", arguments: arguments) ?? 0
                let known = try Int64.fetchOne(db, sql: "SELECT through FROM chat_read WHERE scope = ? AND author = ?", arguments: arguments) ?? 0
                let through = UInt64(max(known, min(firstUnread.map { $0 - 1 } ?? last, last)))
                positions[key] = (through, Int64(through) > known, marks.filter { $0.device == author && $0.sequence > through })
            }
            return positions
        }
        var receipts: [LogScope: (through: [Dot], beyond: [Dot])] = [:]
        for (key, position) in positions.sorted(by: { $0.key.scope.key.lexicographicallyPrecedes($1.key.scope.key) }) {
            if position.raised {
                try await applyMark(.raise(key: try Self.encoded(key), to: position.through), ChatKinds.read)
                receipts[key.scope, default: ([], [])].through.append(Dot(device: key.author, sequence: position.through))
            }
            for dot in position.beyond {
                try await applyMark(.insert(try Self.encoded(MessageMark(scope: key.scope, dot: dot))), ChatKinds.readBeyond)
                receipts[key.scope, default: ([], [])].beyond.append(dot)
            }
            await refresh(key.scope)
        }
        guard readReceipts else { return }
        for (scope, receipt) in receipts where scope != .own(me.person) {
            guard await canWrite(scope) else { continue }
            _ = try await engine.append(try ChatKinds.payload(ChatKinds.receipt, Receipt(through: receipt.through.sorted(), beyond: receipt.beyond.sorted())), to: scope)
        }
    }

    package func setReadReceipts(_ enabled: Bool) async throws(BurrowError) {
        try await applyMark(.set(key: ChatKinds.readReceipts, value: try Self.encoded(enabled)), ChatKinds.settings)
    }

    package func search(_ text: String, in scope: Scope?) async throws(BurrowError) -> [Message] {
        let query = text.precomposedStringWithCanonicalMapping
        guard !query.isEmpty else { return [] }
        let pattern = "%" + query.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
        let rows = try read { db -> [StoredMessage] in
            var sql = "SELECT \(StoredMessage.columns.split(separator: ", ").map { "m." + $0 }.joined(separator: ", ")) FROM chat_search s JOIN chat_messages m ON m.scope = s.scope AND m.author = s.author AND m.sequence = s.sequence WHERE s.text LIKE ? ESCAPE '\\' AND m.deleted = 0 AND m.cleared = 0"
            var arguments: StatementArguments = [pattern]
            if let scope {
                sql += " AND m.scope = ?"
                arguments += [LogScope(scope, me: me.person).key]
            }
            sql += " ORDER BY m.time, m.author, m.sequence"
            return try Row.fetchAll(db, sql: sql, arguments: arguments).compactMap { try StoredMessage(row: $0, db) }
        }
        return await built(rows)
    }

    private func applyMark(_ operation: RecordOperation, _ kind: KindDescriptor) async throws(BurrowError) {
        try await engine.apply(operation, to: kind.name)
        await reconcile(kind, try await engine.state(of: kind.name))
    }

    static func dot(_ id: MessageID) -> Dot {
        Dot(device: id.author, sequence: id.sequence)
    }

    static func check(_ content: ChatContent) throws(BurrowError) {
        if case .text(let text) = content, text.utf8.count > Limits.textBytes { throw .tooLarge(limit: Limits.textBytes) }
    }

    static func check(_ payload: AppPayload?) throws(BurrowError) {
        if let payload, payload.bytes.count > Limits.momentPayloadBytes { throw .tooLarge(limit: Limits.momentPayloadBytes) }
    }

    static func encoded(_ value: some Encodable) throws(BurrowError) -> Data {
        guard let bytes = try? Wire.encode(value) else { throw .invalid }
        return bytes
    }
}
