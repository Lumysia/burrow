import BurrowCore
import BurrowSync
import Foundation
import GRDB

enum NoteState: Int {
    case entry = 0
    case note = 1
    case replacedNote = 2
}

enum Cut: Int, CaseIterable {
    case cleared = 1
    case hidden = 2

    var column: String {
        switch self {
        case .cleared: "cleared"
        case .hidden: "hidden"
        }
    }

    static func fetch(_ cut: Cut, in scope: LogScope, _ db: Database) throws -> ChatCutoff? {
        try Data.fetchOne(db, sql: "SELECT cutoff FROM chat_cutoffs WHERE scope = ? AND kind = ?", arguments: [scope.key, cut.rawValue])
            .flatMap { try? Wire.decode(ChatCutoff.self, from: $0, limit: ChatKinds.cleared.maximumBytes) }
    }
}

enum Mark: Int {
    case read = 1
    case deleted = 2
}

package final class ChatProjection: LogProjection {
    package static let schema = Schema(owner: "chats", statements: [
        "CREATE TABLE chat_messages (scope BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, sender BLOB NOT NULL, time INTEGER NOT NULL, live INTEGER NOT NULL, body BLOB NOT NULL, mine INTEGER NOT NULL, read INTEGER NOT NULL, gone INTEGER NOT NULL, note INTEGER NOT NULL, cleared INTEGER NOT NULL, hidden INTEGER NOT NULL, app_kind TEXT NOT NULL, PRIMARY KEY (scope, author, sequence)) WITHOUT ROWID",
        "CREATE INDEX chat_messages_time ON chat_messages (scope, time, author, sequence)",
        "CREATE INDEX chat_messages_unread ON chat_messages (scope) WHERE mine = 0 AND read = 0 AND gone = 0 AND cleared = 0",
        "CREATE TABLE chat_app_kinds (kind TEXT PRIMARY KEY NOT NULL) WITHOUT ROWID",
        "CREATE TABLE chat_changes (scope BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, sender BLOB NOT NULL, time INTEGER NOT NULL, target_author BLOB NOT NULL, target_sequence INTEGER NOT NULL, change BLOB NOT NULL, PRIMARY KEY (scope, author, sequence)) WITHOUT ROWID",
        "CREATE INDEX chat_changes_target ON chat_changes (scope, target_author, target_sequence)",
        "CREATE TABLE chat_read (scope BLOB NOT NULL, author BLOB NOT NULL, through INTEGER NOT NULL, PRIMARY KEY (scope, author)) WITHOUT ROWID",
        "CREATE TABLE chat_marked (scope BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, mark INTEGER NOT NULL, PRIMARY KEY (scope, author, sequence, mark)) WITHOUT ROWID",
        "CREATE TABLE chat_cutoffs (scope BLOB NOT NULL, kind INTEGER NOT NULL, cutoff BLOB NOT NULL, PRIMARY KEY (scope, kind)) WITHOUT ROWID",
        "CREATE VIRTUAL TABLE chat_search USING fts5(text, scope UNINDEXED, author UNINDEXED, sequence UNINDEXED, tokenize = 'trigram')",
    ] + FileList.chats.statements, derived: true)

    package static let keptSchema = Schema(owner: "chats kept", statements: [
        "CREATE TABLE chat_receipts (scope BLOB NOT NULL, reader BLOB NOT NULL, author BLOB NOT NULL, through INTEGER NOT NULL, PRIMARY KEY (scope, reader, author)) WITHOUT ROWID",
        "CREATE TABLE chat_receipts_beyond (scope BLOB NOT NULL, reader BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, PRIMARY KEY (scope, reader, author, sequence)) WITHOUT ROWID",
        "CREATE TABLE chat_noted (scope BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, sender BLOB NOT NULL, time INTEGER NOT NULL, body BLOB NOT NULL, PRIMARY KEY (scope, author, sequence)) WITHOUT ROWID",
    ])

    package static let readTimesSchema = Schema(owner: "chats read times", statements: [
        "CREATE TABLE chat_read_times (scope BLOB NOT NULL, reader BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, exact INTEGER NOT NULL, time INTEGER NOT NULL, PRIMARY KEY (scope, reader, author, sequence, exact)) WITHOUT ROWID",
    ])

    package static let schemas = [schema, keptSchema, readTimesSchema]

    static let forApp = "app_kind IN (SELECT kind FROM chat_app_kinds)"
    static let shown = "gone = 0 AND cleared = 0 AND NOT \(forApp)"
    package static func isUnread(_ dot: Dot, in scope: LogScope, _ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM chat_messages WHERE scope = ? AND author = ? AND sequence = ? AND \(unread))", arguments: [scope.key, dot.device.bytes, Int64(dot.sequence)]) ?? false
    }

    static let unread = "mine = 0 AND read = 0 AND \(shown)"

    package var owner: String { Self.schema.owner }

    let me: PersonID
    let groups: GroupBook
    let files: FileScopes
    let holdings: AsyncStream<LogScope>
    private let holdingsContinuation: AsyncStream<LogScope>.Continuation
    let regroupings: AsyncStream<Void>
    private let regroupingsContinuation: AsyncStream<Void>.Continuation

    package init(me: PersonID, groups: GroupBook, files: FileScopes) {
        self.me = me
        self.groups = groups
        self.files = files
        (holdings, holdingsContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
        (regroupings, regroupingsContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    package func apply(_ message: LoggedMessage, _ db: Database) throws {
        switch message.payload.kind {
        case ChatKinds.message.name:
            guard let chat = ChatKinds.decoded(ChatMessage.self, message.payload, ChatKinds.message) else { return }
            guard groups.allowsPost(message) else { return }
            try insert(chat, scope: message.scope, dot: message.dot, sender: message.author, time: message.shownTime, live: message.arrival == .live, note: .entry, db)
        case ChatKinds.change.name:
            guard groups.allowsPost(message), let change = ChatKinds.decoded(ChatChange.self, message.payload, ChatKinds.change) else { return }
            try db.execute(sql: "INSERT OR IGNORE INTO chat_changes (scope, author, sequence, sender, time, target_author, target_sequence, change) VALUES (?, ?, ?, ?, ?, ?, ?, ?)", arguments: [
                message.scope.key, message.dot.device.bytes, Int64(message.dot.sequence), message.author.bytes, Int64(clamping: message.time.milliseconds),
                change.target.device.bytes, Int64(change.target.sequence), try Wire.encode(change),
            ])
            if try isUnsent(change.target, from: message.scope, db) {
                try db.execute(sql: "UPDATE chat_messages SET gone = 1 WHERE scope = ? AND author = ? AND sequence = ?", arguments: [message.scope.key, change.target.device.bytes, Int64(change.target.sequence)])
            }
            try reindex(message.scope, change.target, db)
        case ChatKinds.receipt.name:
            guard let receipt = ChatKinds.decoded(Receipt.self, message.payload, ChatKinds.receipt) else { return }
            let time = Int64(clamping: message.shownTime.milliseconds)
            for mark in receipt.through {
                try db.execute(sql: "INSERT INTO chat_receipts (scope, reader, author, through) VALUES (?, ?, ?, ?) ON CONFLICT DO UPDATE SET through = max(through, excluded.through)", arguments: [
                    message.scope.key, message.author.bytes, mark.device.bytes, Int64(clamping: mark.sequence),
                ])
                try noteReadTime(of: mark, exact: false, in: message.scope, by: message.author, at: time, db)
            }
            for dot in receipt.beyond {
                try db.execute(sql: "INSERT OR IGNORE INTO chat_receipts_beyond (scope, reader, author, sequence) VALUES (?, ?, ?, ?)", arguments: [
                    message.scope.key, message.author.bytes, dot.device.bytes, Int64(clamping: dot.sequence),
                ])
                try noteReadTime(of: dot, exact: true, in: message.scope, by: message.author, at: time, db)
            }
        default:
            break
        }
    }

    private func isUnsent(_ dot: Dot, from scope: LogScope, _ db: Database) throws -> Bool {
        guard case .own = scope else { return false }
        return try Data.fetchAll(db, sql: "SELECT change FROM chat_changes WHERE scope = ? AND target_author = ? AND target_sequence = ?", arguments: [scope.key, dot.device.bytes, Int64(dot.sequence)])
            .contains { if case .retract = try? Wire.decode(ChatChange.self, from: $0, limit: ChatKinds.change.maximumBytes) { true } else { false } }
    }

    private func noteReadTime(of dot: Dot, exact: Bool, in scope: LogScope, by reader: PersonID, at time: Int64, _ db: Database) throws {
        try db.execute(sql: "INSERT INTO chat_read_times (scope, reader, author, sequence, exact, time) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT DO UPDATE SET time = min(time, excluded.time)", arguments: [
            scope.key, reader.bytes, dot.device.bytes, Int64(clamping: dot.sequence), exact, time,
        ])
    }

    package func registered(_ kinds: [KindDescriptor], _ db: Database) throws {
        var changed = 0
        for kind in kinds {
            let change = kind.isReadByApp ? "INSERT OR IGNORE INTO chat_app_kinds (kind) VALUES (?)" : "DELETE FROM chat_app_kinds WHERE kind = ?"
            try db.execute(sql: change, arguments: [kind.name.rawValue])
            changed += db.changesCount
        }
        if changed > 0 { db.afterNextTransaction { [regroupingsContinuation] _ in regroupingsContinuation.yield() } }
    }

    package func holdingsChanged(in scope: LogScope) async {
        holdingsContinuation.yield(scope)
    }

    func insert(_ chat: ChatMessage, scope: LogScope, dot: Dot, sender: PersonID, time: HybridTime, live: Bool, note: NoteState, _ db: Database) throws {
        let mine = sender == me
        let arguments: StatementArguments = [scope.key, dot.device.bytes, Int64(dot.sequence)]
        let marks = try Set(Int.fetchAll(db, sql: "SELECT mark FROM chat_marked WHERE scope = ? AND author = ? AND sequence = ?", arguments: arguments))
        let through = try Int64.fetchOne(db, sql: "SELECT through FROM chat_read WHERE scope = ? AND author = ?", arguments: [scope.key, dot.device.bytes]) ?? 0
        let read = mine || !live || Int64(dot.sequence) <= through || marks.contains(Mark.read.rawValue)
        let gone = try marks.contains(Mark.deleted.rawValue) || isUnsent(dot, from: scope, db)
        let cuts = try Cut.allCases.map { try Cut.fetch($0, in: scope, db)?.covers(dot) ?? false }
        try db.execute(sql: """
            INSERT INTO chat_messages (scope, author, sequence, sender, time, live, body, mine, read, gone, note, cleared, hidden, app_kind) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT DO UPDATE SET sender = excluded.sender, time = excluded.time, body = excluded.body, app_kind = excluded.app_kind, note = \(NoteState.replacedNote.rawValue) WHERE note = \(NoteState.note.rawValue) AND excluded.note = \(NoteState.entry.rawValue)
            """, arguments: arguments + [sender.bytes, Int64(clamping: time.milliseconds), live, try Wire.encode(chat), mine, read, gone, note.rawValue] + StatementArguments(cuts) + [chat.content.appKind])
        for attachment in chat.attachments { try files.offer(attachment, in: scope, at: time, listedIn: .chats, db) }
        try keepNote(note == .note ? chat : nil, scope: scope, dot: dot, sender: sender, time: time, db)
        try reindex(scope, dot, db)
    }

    func keepNote(_ chat: ChatMessage?, scope: LogScope, dot: Dot, sender: PersonID, time: HybridTime, _ db: Database) throws {
        let key: StatementArguments = [scope.key, dot.device.bytes, Int64(dot.sequence)]
        guard let chat else { return try db.execute(sql: "DELETE FROM chat_noted WHERE scope = ? AND author = ? AND sequence = ?", arguments: key) }
        try db.execute(sql: "INSERT INTO chat_noted (scope, author, sequence, sender, time, body) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT DO UPDATE SET body = excluded.body", arguments: key + [
            sender.bytes, Int64(clamping: time.milliseconds), try Wire.encode(chat),
        ])
    }

    package func rebuilt(_ db: Database) throws {
        for row in try Row.fetchAll(db, sql: "SELECT scope, author, sequence, sender, time, body FROM chat_noted") {
            guard let scope = try? Wire.decode(LogScope.self, from: row["scope"] as Data, limit: 1024), let device = try? DeviceID(bytes: row["author"]),
                  let sender = try? PersonID(bytes: row["sender"]), let chat = try? Wire.decode(ChatMessage.self, from: row["body"] as Data, limit: ChatKinds.message.maximumBytes)
            else { continue }
            let dot = Dot(device: device, sequence: UInt64(row["sequence"] as Int64))
            guard try StoredMessage.fetch(scope, dot, db) == nil else { continue }
            try insert(chat, scope: scope, dot: dot, sender: sender, time: HybridTime(milliseconds: UInt64(row["time"] as Int64), counter: 0, device: device), live: true, note: .note, db)
        }
    }

    func reindex(_ scope: LogScope, _ dot: Dot, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM chat_search WHERE scope = ? AND author = ? AND sequence = ?", arguments: [scope.key, dot.device.bytes, Int64(dot.sequence)])
        guard let stored = try StoredMessage.fetch(scope, dot, db), !stored.isGone, let content = stored.current.content else { return }
        try db.execute(sql: "INSERT INTO chat_search (text, scope, author, sequence) VALUES (?, ?, ?, ?)", arguments: [
            content.searchable.precomposedStringWithCanonicalMapping, scope.key, dot.device.bytes, Int64(dot.sequence),
        ])
    }
}

package enum CarriedText: Hashable, Sendable {
    case message(AppPayload)
    case retracted
}

extension ChatProjection {
    package static func carried(in scope: LogScope, _ dot: Dot, _ db: Database) throws -> CarriedText? {
        guard let stored = try StoredMessage.fetch(scope, dot, db), stored.chat.attachments.isEmpty else { return nil }
        switch stored.current.content {
        case nil:
            return .retracted
        case .text(let text):
            return (try? ChatKinds.payload(ChatKinds.message, ChatMessage(content: .text(text), attachments: [], replyTo: stored.chat.replyTo))).map(CarriedText.message)
        case .app:
            return nil
        }
    }
}

package struct SentMessage: Hashable, Sendable {
    package let dot: Dot
    package let edit: Dot?
    package let time: UInt64
    package let content: MessageContent
    package let attachments: [String]
}

extension ChatProjection {
    package static func sent(by author: DeviceID, in scope: LogScope, after sequence: UInt64, since time: UInt64, _ db: Database) throws -> [SentMessage] {
        let forApp = Set(try String.fetchAll(db, sql: "SELECT kind FROM chat_app_kinds"))
        return try Row.fetchAll(
            db, sql: "SELECT \(StoredMessage.columns) FROM chat_messages WHERE scope = ? AND author = ? AND sequence > ? AND time >= ? AND gone = 0 AND NOT \(Self.forApp) ORDER BY sequence",
            arguments: [scope.key, author.bytes, Int64(clamping: sequence), Int64(clamping: time)]
        ).compactMap { row in
            guard let stored = try StoredMessage(row: row, db), let content = stored.current.content, !forApp.contains(content.appKind) else { return nil }
            return SentMessage(dot: stored.dot, edit: stored.current.edit, time: stored.time, content: content.content, attachments: stored.chat.attachments.map(\.mediaType))
        }
    }
}

extension ChatProjection {
    package static func newest(by author: DeviceID, in scope: LogScope, _ db: Database) throws -> UInt64 {
        UInt64(clamping: try Int64.fetchOne(db, sql: "SELECT MAX(sequence) FROM chat_messages WHERE scope = ? AND author = ?", arguments: [scope.key, author.bytes]) ?? 0)
    }
}

struct EditOrder: Comparable {
    let time: Int64
    let author: Data
    let sequence: Int64

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.time != rhs.time { return lhs.time < rhs.time }
        if lhs.author != rhs.author { return lhs.author.lexicographicallyPrecedes(rhs.author) }
        return lhs.sequence < rhs.sequence
    }
}

struct StoredMessage {
    let scope: LogScope
    let dot: Dot
    let sender: PersonID
    let time: UInt64
    let live: Bool
    let chat: ChatMessage
    let mine: Bool
    let read: Bool
    let isGone: Bool
    let note: NoteState
    let cleared: Bool
    let forApp: Bool
    let current: Current

    struct Current {
        let content: ChatContent?
        let edit: Dot?

        var isEdited: Bool { edit != nil }
    }

    static let columns = "scope, author, sequence, sender, time, live, body, mine, read, gone, note, cleared, \(ChatProjection.forApp) AS for_app"

    static func fetch(_ scope: LogScope, _ dot: Dot, _ db: Database) throws -> StoredMessage? {
        try Row.fetchOne(db, sql: "SELECT \(columns) FROM chat_messages WHERE scope = ? AND author = ? AND sequence = ?", arguments: [scope.key, dot.device.bytes, Int64(dot.sequence)])
            .flatMap { try StoredMessage(row: $0, db) }
    }

    init?(row: Row, _ db: Database) throws {
        guard let scope = try? Wire.decode(LogScope.self, from: row["scope"], limit: 1024),
              let author = try? DeviceID(bytes: row["author"]),
              let sender = try? PersonID(bytes: row["sender"]),
              let chat = try? Wire.decode(ChatMessage.self, from: row["body"], limit: ChatKinds.message.maximumBytes)
        else { return nil }
        self.scope = scope
        dot = Dot(device: author, sequence: UInt64(row["sequence"] as Int64))
        self.sender = sender
        time = UInt64(row["time"] as Int64)
        live = row["live"]
        self.chat = chat
        mine = row["mine"]
        read = row["read"]
        isGone = row["gone"]
        note = NoteState(rawValue: row["note"]) ?? .entry
        cleared = row["cleared"]
        forApp = row["for_app"]
        current = try Self.current(of: chat, scope: scope, dot: dot, sender: sender, db)
    }

    private static func current(of chat: ChatMessage, scope: LogScope, dot: Dot, sender: PersonID, _ db: Database) throws -> Current {
        let rows = try Row.fetchAll(db, sql: "SELECT author, sequence, time, change FROM chat_changes WHERE scope = ? AND target_author = ? AND target_sequence = ? AND sender = ?", arguments: [
            scope.key, dot.device.bytes, Int64(dot.sequence), sender.bytes,
        ])
        var latest: (order: EditOrder, dot: Dot, content: ChatContent)?
        for row in rows {
            guard let change = try? Wire.decode(ChatChange.self, from: row["change"], limit: ChatKinds.change.maximumBytes) else { continue }
            switch change {
            case .retract:
                return Current(content: nil, edit: nil)
            case .edit(_, let content):
                let order = EditOrder(time: row["time"], author: row["author"], sequence: row["sequence"])
                if latest.map({ $0.order < order }) ?? true { latest = (order, Dot(device: try DeviceID(bytes: order.author), sequence: UInt64(order.sequence)), content) }
            }
        }
        return Current(content: latest?.content ?? chat.content, edit: latest?.dot)
    }
}
