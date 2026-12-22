import BurrowCore
import BurrowSync
import Foundation
import GRDB

extension Chats {
    func reconcile(_ kind: KindDescriptor, _ state: RecordState) async {
        let touched: Set<LogScope>
        switch (kind.name, state) {
        case (ChatKinds.read.name, .maximum(let values)):
            touched = (try? write { db in
                var touched = Set<LogScope>()
                for (key, through) in values {
                    guard let key = try? Wire.decode(LogKey.self, from: key, limit: kind.maximumBytes) else { continue }
                    try db.execute(sql: "INSERT INTO chat_read (scope, author, through) VALUES (?, ?, ?) ON CONFLICT DO UPDATE SET through = max(through, excluded.through)", arguments: [key.scope.key, key.author.bytes, Int64(clamping: through)])
                    try db.execute(sql: "UPDATE chat_messages SET read = 1 WHERE scope = ? AND author = ? AND sequence <= ? AND read = 0", arguments: [key.scope.key, key.author.bytes, Int64(clamping: through)])
                    if db.changesCount > 0 { touched.insert(key.scope) }
                }
                return touched
            }) ?? []
        case (ChatKinds.readBeyond.name, .set(let elements)):
            touched = mark(elements, .read, kind)
        case (ChatKinds.deleted.name, .set(let elements)):
            touched = mark(elements, .deleted, kind)
        case (ChatKinds.cleared.name, .latest(let values)), (ChatKinds.hidden.name, .latest(let values)):
            let cut: Cut = kind.name == ChatKinds.cleared.name ? .cleared : .hidden
            touched = (try? write { db in
                var touched = Set<LogScope>()
                for (key, value) in values {
                    guard let scope = try? Wire.decode(LogScope.self, from: key, limit: 1024), let cutoff = try? Wire.decode(ChatCutoff.self, from: value, limit: kind.maximumBytes),
                          try Cut.fetch(cut, in: scope, db) != cutoff
                    else { continue }
                    try db.execute(sql: "INSERT INTO chat_cutoffs (scope, kind, cutoff) VALUES (?, ?, ?) ON CONFLICT DO UPDATE SET cutoff = excluded.cutoff", arguments: [scope.key, cut.rawValue, value])
                    try db.execute(sql: "UPDATE chat_messages SET \(cut.column) = 0 WHERE scope = ?", arguments: [scope.key])
                    for dot in cutoff.through {
                        try db.execute(sql: "UPDATE chat_messages SET \(cut.column) = 1 WHERE scope = ? AND author = ? AND sequence <= ?", arguments: [scope.key, dot.device.bytes, Int64(clamping: dot.sequence)])
                    }
                    for dot in cutoff.notes {
                        try db.execute(sql: "UPDATE chat_messages SET \(cut.column) = 1 WHERE scope = ? AND author = ? AND sequence = ?", arguments: [scope.key, dot.device.bytes, Int64(clamping: dot.sequence)])
                    }
                    touched.insert(scope)
                }
                return touched
            }) ?? []
        case (HeldMark.kind.name, .maximum(let values)):
            let marks: [HeldMark: UInt64] = Self.decoded(values, kind)
            touched = Set(marks.filter { held[$0.key] != $0.value }.map(\.key.scope))
            held = marks
        case (NotedMark.kind.name, .maximum(let values)):
            let marks: [LogKey: UInt64] = Self.decoded(values, kind)
            touched = Set(marks.filter { noted[$0.key] != $0.value }.map(\.key.scope))
            noted = marks
        case (ChatKinds.settings.name, .latest(let values)):
            readReceipts = values[ChatKinds.readReceipts].flatMap { try? Wire.decode(Bool.self, from: $0, limit: 16) } ?? true
            touched = []
        default:
            touched = []
        }
        let removes = kind.name == ChatKinds.deleted.name || kind.name == ChatKinds.cleared.name
        for scope in touched {
            if removes { await showGone(in: scope) } else { await refresh(scope) }
        }
    }

    private static func decoded<Key: Decodable & Hashable>(_ values: [Data: UInt64], _ kind: KindDescriptor) -> [Key: UInt64] {
        var marks: [Key: UInt64] = [:]
        for (key, through) in values {
            if let mark = try? Wire.decode(Key.self, from: key, limit: kind.maximumBytes) { marks[mark] = through }
        }
        return marks
    }

    func showGone(in scope: LogScope) async {
        await forgetGone(in: scope)
        await refresh(scope)
    }

    private func forgetGone(in scope: LogScope) async {
        guard let visible = visible(scope), let view = views[visible] else { return }
        let gone = (try? read { db in
            try Row.fetchAll(db, sql: "SELECT author, sequence FROM chat_messages WHERE scope = ? AND NOT (\(ChatProjection.shown))", arguments: [scope.key])
                .compactMap { row in (try? DeviceID(bytes: row["author"])).map { MessageID(scope: visible, author: $0, sequence: UInt64(row["sequence"] as Int64)) } }
        }) ?? []
        await MainActor.run { for id in gone { view.forget(id) } }
    }

    private func mark(_ elements: Set<Data>, _ mark: Mark, _ kind: KindDescriptor) -> Set<LogScope> {
        let column = mark == .read ? "read" : "deleted"
        return (try? write { db in
            var touched = Set<LogScope>()
            for element in elements {
                guard let marked = try? Wire.decode(MessageMark.self, from: element, limit: kind.maximumBytes) else { continue }
                let arguments: StatementArguments = [marked.scope.key, marked.dot.device.bytes, Int64(marked.dot.sequence)]
                try db.execute(sql: "INSERT OR IGNORE INTO chat_marked (scope, author, sequence, mark) VALUES (?, ?, ?, \(mark.rawValue))", arguments: arguments)
                guard db.changesCount > 0 else { continue }
                try db.execute(sql: "UPDATE chat_messages SET \(column) = 1 WHERE scope = ? AND author = ? AND sequence = ?", arguments: arguments)
                if mark == .deleted { try projection.reindex(marked.scope, marked.dot, db) }
                touched.insert(marked.scope)
            }
            return touched
        }) ?? []
    }
}
