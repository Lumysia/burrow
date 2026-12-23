import BurrowCore
import Foundation

package enum LogScope: Hashable, Sendable, Codable {
    case own(PersonID)
    case pair(PersonID, PersonID)
    case group(GroupID)
    case roster(GroupID)

    package init(_ scope: Scope, me: PersonID) {
        switch scope {
        case .own: self = .own(me)
        case .pair(let other): self = .pair(min(me, other), max(me, other))
        case .group(let group): self = .group(group)
        }
    }

    package func scope(for me: PersonID) -> Scope? {
        switch self {
        case .own(let person): person == me ? .own : nil
        case .pair(let first, let second): first == me ? .pair(second) : second == me ? .pair(first) : nil
        case .group(let group): .group(group)
        case .roster: nil
        }
    }

    package var key: Data { try! Wire.encode(self) }
}

package struct Dot: Hashable, Comparable, Sendable, Codable {
    package let device: DeviceID
    package let sequence: UInt64

    package init(device: DeviceID, sequence: UInt64) {
        self.device = device
        self.sequence = sequence
    }

    package static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.device, lhs.sequence) < (rhs.device, rhs.sequence)
    }
}

package struct Origin: Hashable, Sendable, Codable {
    package let dot: Dot
    package let time: HybridTime

    package init(dot: Dot, time: HybridTime) {
        self.dot = dot
        self.time = time
    }
}

package enum RecordChange: Hashable, Sendable, Codable {
    case set(key: Data, value: Data?, replaces: [Dot])
    case insert(Data)
    case remove(Data, observed: [Dot])
    case setOwn(Data)
    case raise(key: Data, to: UInt64)

    func fits(_ rule: MergeRule) -> Bool {
        switch (self, rule) {
        case (.set, .latestPerKey), (.insert, .addRemoveSet), (.insert, .growOnlySet), (.remove, .addRemoveSet), (.setOwn, .perDevice), (.raise, .maximum): true
        default: false
        }
    }
}

package enum EntryContent: Hashable, Sendable, Codable {
    case record(kind: KindName, rule: MergeRule, change: RecordChange, origin: Origin?)
    case copy(SignedEntry)
    case message(AppPayload)
    case pruned([ClosedRange<UInt64>])
    case senderKey(id: Digest, readers: [DeviceID])
}

package struct EntryBody: Hashable, Sendable, Codable {
    package let scope: LogScope
    package let author: DeviceID
    package let sequence: UInt64
    package let previous: Digest?
    package let basis: Digest?
    package let time: HybridTime
    package let content: EntryContent

    package var dot: Dot { Dot(device: author, sequence: sequence) }
}

package struct SignedEntry: Hashable, Sendable, Codable {
    package let body: Data
    package let signature: Signature

    package static let maximumBytes = 256 * 1024
    static let bodyBytes = maximumBytes - 8 * 1024

    package init(_ body: EntryBody, signedBy key: SigningKey) throws(BurrowError) {
        guard let bytes = try? Wire.encode(body) else { throw .invalid }
        guard bytes.count <= Self.bodyBytes else { throw .tooLarge(limit: Self.bodyBytes) }
        self.body = bytes
        signature = key.sign(bytes, for: .logEntry)
    }

    package var digest: Digest { signature.suite.digest(.logEntryID, body) }

    package func decoded() -> EntryBody? {
        try? Wire.decode(EntryBody.self, from: body, limit: Self.bodyBytes)
    }

    package func isSigned(by key: VerifyingKey) -> Bool {
        key.isValidSignature(signature, for: body, purpose: .logEntry)
    }
}
