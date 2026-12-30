import BurrowCore
import Foundation
import GRDB

enum LogProof {
    case missing
    case refuted
    case proven(from: UInt64, notes: [EntryBody])
}

struct PruneNote {
    let ranges: [(range: ClosedRange<UInt64>, before: Digest?)]

    init?(_ body: EntryBody) {
        guard case .pruned(let ranges, let before) = body.content else { return nil }
        var digests = (before ?? []).makeIterator()
        self.ranges = ranges.map { range in (range, range.lowerBound > 1 ? digests.next() : nil) }.filter { $0.range.lowerBound > 0 && $0.range.upperBound < body.sequence }
    }

    static func content(_ expired: [(sequence: UInt64, previous: Digest?)]) -> EntryContent {
        let ranges = SyncEngine.ranges(expired.map(\.sequence))
        let previous = Dictionary(expired.map { ($0.sequence, $0.previous) }, uniquingKeysWith: { first, _ in first })
        let before = ranges.filter { $0.lowerBound > 1 }.compactMap { previous[$0.lowerBound] ?? nil }
        return .pruned(ranges, before: before.count == ranges.count { $0.lowerBound > 1 } ? before : nil)
    }
}

extension Database {
    func proof(of anchor: LogAnchor, above position: LogPosition, in scope: LogScope) throws -> LogProof {
        let point = anchor.point
        guard let head = point.head else { return .proven(from: point.sequence + 1, notes: []) }
        let pruned = try pruned(scope, point.device).map(\.range)
        var bridges: [(range: ClosedRange<UInt64>, before: Digest?)] = []
        var notes: [EntryBody] = []
        var (sequence, expected) = (point.sequence, head as Digest?)
        while sequence > position.contiguous {
            if anchor.isStrict, expected == nil { return .proven(from: sequence + 1, notes: notes) }
            if let signed = try storedEntry(scope, point.device, sequence)?.signed, expected.map({ $0 == signed.digest }) ?? true, let body = signed.decoded() {
                if let note = PruneNote(body) {
                    bridges += note.ranges
                    notes.append(body)
                }
                (sequence, expected) = (sequence - 1, body.previous)
                continue
            }
            let gaps = bridges.filter { $0.range.contains(sequence) }
            if let bridge = gaps.first(where: { $0.before != nil || $0.range.lowerBound == 1 }) {
                (sequence, expected) = (bridge.range.lowerBound - 1, bridge.before)
            } else if let gap = gaps.first?.range ?? pruned.first(where: { $0.contains(sequence) }) {
                (sequence, expected) = (anchor.isStrict ? sequence : gap.lowerBound - 1, nil)
            } else {
                return .missing
            }
        }
        if sequence == position.contiguous, let held = position.head, let expected, held != expected { return .refuted }
        return .proven(from: position.contiguous + 1, notes: notes)
    }

    func record(_ note: EntryBody, above position: LogPosition) throws {
        for (range, _) in PruneNote(note)?.ranges ?? [] {
            if range.lowerBound <= position.contiguous {
                try recordPruned(range.lowerBound...min(range.upperBound, position.contiguous), unseen: false, note.scope, note.author)
            }
            if range.upperBound > position.contiguous {
                try recordPruned(max(range.lowerBound, position.contiguous + 1)...range.upperBound, unseen: true, note.scope, note.author)
            }
        }
    }
}
