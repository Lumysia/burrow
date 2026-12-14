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
                    guard let key = try? Wire.decode(ReadKey.self, from: key, limit: kind.maximumBytes) else { continue }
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
            let column = kind.name == ChatKinds.cleared.name ? "cleared" : "hidden"
            touched = (try? write { db in
                var touched = Set<LogScope>()
                for (key, value) in values {
                    guard let scope = try? Wire.decode(LogScope.self, from: key, limit: 1024), let time = try? Wire.decode(UInt64.self, from: value, limit: 16) else { continue }
                    try db.execute(sql: "INSERT INTO chat_scopes (scope, cleared, hidden) VALUES (?, -1, -1) ON CONFLICT DO NOTHING", arguments: [scope.key])
                    try db.execute(sql: "UPDATE chat_scopes SET \(column) = ? WHERE scope = ? AND \(column) != ?", arguments: [Int64(clamping: time), scope.key, Int64(clamping: time)])
                    if db.changesCount > 0 { touched.insert(scope) }
                }
                return touched
            }) ?? []
        case (ChatKinds.settings.name, .latest(let values)):
            readReceipts = values[ChatKinds.readReceipts].flatMap { try? Wire.decode(Bool.self, from: $0, limit: 16) } ?? true
            touched = []
        default:
            touched = []
        }
        for scope in touched { await refresh(scope) }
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
