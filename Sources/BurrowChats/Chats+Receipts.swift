import BurrowCore
import BurrowSync
import Foundation
import GRDB

struct Audience {
    let windows: [PersonID: ReaderWindows]
    var sharing: [PersonID: Bool] = [:]
}

extension Chats {
    func audience(of scope: LogScope) -> Audience {
        switch scope {
        case .pair(let first, let second):
            return Audience(windows: Dictionary(uniqueKeysWithValues: Set([first, second]).subtracting([me.person]).map { ($0, ReaderWindows(periods: [.init(from: [:], through: nil)])) }))
        case .group(let group):
            let book = groups.book
            return Audience(windows: Dictionary(uniqueKeysWithValues: book.members(of: group).filter { $0 != me.person }.map { ($0, book.windows(of: $0, in: group) ?? ReaderWindows(periods: [])) }))
        case .own, .roster:
            return Audience(windows: [:])
        }
    }

    func receipts(of row: StoredMessage, holders: [DeviceID: UInt64], owners: [DeviceID: PersonID], audience: inout Audience) async -> MessageReceipts {
        let (read, readAt) = readers(of: row)
        let holding = Set(holders.compactMap { reporter, through in through >= row.dot.sequence ? owners[reporter] : nil }).subtracting([me.person])
        let waiting = Set(audience.windows.filter { $0.value.covers(row.dot) }.keys).subtracting(read)
        var unshared: Set<PersonID> = []
        for person in waiting {
            if audience.sharing[person] == nil { audience.sharing[person] = await sharesReceipts(person, in: row.scope) }
            if audience.sharing[person] == false { unshared.insert(person) }
        }
        return MessageReceipts(read: read, readAt: readAt, delivered: holding.union(read), awaited: waiting.subtracting(unshared), unshared: unshared)
    }

    private func readers(of row: StoredMessage) -> (Set<PersonID>, [PersonID: Date]) {
        let arguments: StatementArguments = [row.scope.key, row.dot.device.bytes, Int64(row.dot.sequence), me.person.bytes]
        guard let (readers, times) = try? read({ db in
            (
                try Data.fetchAll(db, sql: "SELECT reader FROM chat_receipts WHERE scope = ?1 AND author = ?2 AND through >= ?3 AND reader != ?4 UNION SELECT reader FROM chat_receipts_beyond WHERE scope = ?1 AND author = ?2 AND sequence = ?3 AND reader != ?4", arguments: arguments),
                try Row.fetchAll(db, sql: "SELECT reader, MIN(time) AS time FROM chat_read_times WHERE scope = ?1 AND author = ?2 AND reader != ?4 AND (exact = 0 AND sequence >= ?3 OR exact = 1 AND sequence = ?3) GROUP BY reader", arguments: arguments)
            )
        }) else { return ([], [:]) }
        let readAt = Dictionary(times.compactMap { row -> (PersonID, Date)? in
            guard let reader = try? PersonID(bytes: row["reader"] as Data) else { return nil }
            return (reader, Date(milliseconds: UInt64(clamping: row["time"] as Int64)))
        }, uniquingKeysWith: min)
        return (Set(readers.compactMap { try? PersonID(bytes: $0) }), readAt)
    }

    private func sharesReceipts(_ person: PersonID, in scope: LogScope) async -> Bool {
        let shared: LogScope = if case .group(let group) = scope { .roster(group) } else { scope }
        guard let state = try? await engine.records(of: ChatKinds.receiptSharing.name, rule: .latestPerKey, in: shared, of: person) else { return true }
        return Self.sharesReceipts(state)
    }

    static func sharesReceipts(_ state: RecordState) -> Bool {
        guard case .latest(let values) = state else { return true }
        return values[ChatKinds.readReceipts].flatMap { try? Wire.decode(Bool.self, from: $0, limit: 16) } ?? true
    }

    func refresh(sharedWith person: PersonID) async {
        for scope in await membership.scopes(sharedWith: person) { await refresh(scope) }
    }

    func refreshGroups() async {
        for scope in views.keys { if case .group = scope { await refresh(LogScope(scope, me: me.person)) } }
    }
}
