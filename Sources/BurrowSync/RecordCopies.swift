import BurrowCore
import Foundation
import GRDB

struct RecordWriter: Sendable {
    let person: PersonID
    let keys: [DeviceID: VerifyingKey]
    let others: Set<DeviceID>

    init(_ author: ScopeDevice, among devices: [ScopeDevice]) {
        person = author.peer.person
        keys = Dictionary(devices.filter { $0.peer.person == author.peer.person }.map { ($0.peer.device, $0.verifyingKey) }, uniquingKeysWith: { first, _ in first })
        others = Set(devices.lazy.filter { $0.peer.person != author.peer.person }.map(\.peer.device))
    }

    func mayName(_ dot: Dot) -> Bool { !others.contains(dot.device) }

    func signed(_ original: SignedEntry, by device: DeviceID) -> Bool { keys[device].map(original.isSigned) ?? false }
}

struct RecordCopies {
    static let copiedBytes = SignedEntry.bodyBytes - 16 * 1024

    let source: RecordSlot
    let target: RecordSlot
    let writer: DeviceID
    let listed: Set<DeviceID>

    func owed(_ db: Database) throws -> [EntryContent] {
        let mine = try Records.rows(of: source, db)
        let theirs = try Records.rows(of: target, db)
        let there = Dictionary(grouping: theirs, by: \.item)
        switch source.rule {
        case .latestPerKey:
            return try Self.latest(mine).filter { row in
                guard row.value != nil || there[row.item] != nil else { return false }
                return try Self.latest(there[row.item] ?? []).allSatisfy { $0.time < row.time } && !Records.isRetired(row.dot, in: target, db)
            }.map { row in copy(.set(key: row.item, value: row.value, replaces: (there[row.item] ?? []).map(\.dot)), of: row) }
        case .addRemoveSet:
            let (held, shown) = (Set(mine.map(\.dot)), Set(theirs.map(\.dot)))
            let missing = try mine.filter { try !shown.contains($0.dot) && !Records.isRetired($0.dot, in: target, db) }
            let removed = try theirs.filter { try !held.contains($0.dot) && db.log(source.scope, $0.dot.device).contiguous >= $0.dot.sequence }
            return missing.map { copy(.insert($0.item), of: $0) } + removed.map { copy(.remove($0.item, observed: [$0.dot]), of: $0) }
        case .growOnlySet:
            return Dictionary(grouping: mine, by: \.item).filter { there[$0.key] == nil }.compactMap(\.value.first).sorted { $0.dot < $1.dot }.map { copy(.insert($0.item), of: $0) }
        case .perDevice:
            return try mine.filter { row in there[row.item]?.first.map { $0.dot.sequence < row.dot.sequence } ?? true }.compactMap { row in
                if row.dot.device == writer { return copy(.setOwn(row.value ?? Data()), of: row) }
                guard listed.contains(row.dot.device), let original = try db.storedEntry(source.scope, row.dot.device, row.dot.sequence)?.signed, original.body.count <= Self.copiedBytes else { return nil }
                return .copy(original)
            }
        case .maximum:
            return mine.filter { row in (there[row.item]?.first?.number ?? 0) < row.number ?? 0 }.map { copy(.raise(key: $0.item, to: $0.number ?? 0), of: $0) }
        }
    }

    private func copy(_ change: RecordChange, of row: RecordRow) -> EntryContent {
        .record(kind: source.kind, rule: source.rule, change: change, origin: Origin(dot: row.dot, time: row.time))
    }

    private static func latest(_ rows: [RecordRow]) -> [RecordRow] {
        Dictionary(grouping: rows, by: \.item).values.compactMap { $0.max { $0.time < $1.time } }.sorted { $0.dot < $1.dot }
    }
}
