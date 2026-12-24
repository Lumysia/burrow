import BurrowCore
import BurrowSync
import Foundation

package enum ChatContent: Hashable, Sendable, Codable {
    case text(String)
    case app(AppPayload)

    init?(_ content: MessageContent) {
        switch content {
        case .text(let text): self = .text(text)
        case .app(let payload): self = .app(payload)
        case .retracted: return nil
        }
    }

    var content: MessageContent {
        switch self {
        case .text(let text): .text(text)
        case .app(let payload): .app(payload)
        }
    }

    var appKind: String {
        guard case .app(let payload) = self else { return "" }
        return payload.kind.rawValue
    }

    var searchable: String {
        guard case .text(let text) = self else { return "" }
        return text
    }
}

package struct ChatMessage: Hashable, Sendable, Codable {
    package let content: ChatContent
    package let attachments: [Attachment]
    package let replyTo: Dot?
}

package enum ChatChange: Hashable, Sendable, Codable {
    case edit(target: Dot, content: ChatContent)
    case retract(target: Dot)

    var target: Dot {
        switch self {
        case .edit(let target, _), .retract(let target): target
        }
    }
}

package struct MessageMark: Hashable, Sendable, Codable {
    package let scope: LogScope
    package let dot: Dot
}

package struct ChatCutoff: Hashable, Sendable, Codable {
    package var through: [Dot]
    package var notes: [Dot]

    func covers(_ dot: Dot) -> Bool {
        notes.contains(dot) || through.contains { $0.device == dot.device && dot.sequence <= $0.sequence }
    }

    func merged(with other: ChatCutoff?) -> ChatCutoff {
        var highest: [DeviceID: UInt64] = [:]
        for dot in through + (other?.through ?? []) { highest[dot.device] = max(highest[dot.device] ?? 0, dot.sequence) }
        let through = highest.map { Dot(device: $0.key, sequence: $0.value) }.sorted()
        let cut = ChatCutoff(through: through, notes: [])
        return ChatCutoff(through: through, notes: Set(notes + (other?.notes ?? [])).filter { !cut.covers($0) }.sorted())
    }
}

package struct Receipt: Hashable, Sendable, Codable {
    package let through: [Dot]
    package let beyond: [Dot]

    func payloads() throws(BurrowError) -> [AppPayload] {
        do {
            return [try ChatKinds.payload(ChatKinds.receipt, self)]
        } catch .tooLarge where through.count > 1 || beyond.count > 1 {
            let (first, rest) = (through.count / 2, beyond.count / 2)
            return try Receipt(through: Array(through[..<first]), beyond: Array(beyond[..<rest])).payloads()
                + Receipt(through: Array(through[first...]), beyond: Array(beyond[rest...])).payloads()
        }
    }
}

package enum ChatKinds {
    package static let message = KindDescriptor(name: "burrow.chat", category: .message(version: 1), maximumBytes: 120 * 1024, retention: .forever)
    package static let change = KindDescriptor(name: "burrow.chat-change", category: .message(version: 1), maximumBytes: 20 * 1024, retention: .forever)
    package static let receipt = KindDescriptor(name: "burrow.receipt", category: .message(version: 2), maximumBytes: 8 * 1024, retention: .days(30))
    package static let read = KindDescriptor(name: "burrow.read", category: .record(.maximum, .own), maximumBytes: 256, retention: .forever)
    package static let readBeyond = KindDescriptor(name: "burrow.read-beyond", category: .record(.growOnlySet, .own), maximumBytes: 256, retention: .forever)
    package static let deleted = KindDescriptor(name: "burrow.deleted-message", category: .record(.growOnlySet, .own), maximumBytes: 256, retention: .forever)
    package static let cleared = KindDescriptor(name: "burrow.chat-cleared", category: .record(.latestPerKey, .own), maximumBytes: Limits.kindBytes, retention: .forever)
    package static let hidden = KindDescriptor(name: "burrow.chat-hidden", category: .record(.latestPerKey, .own), maximumBytes: Limits.kindBytes, retention: .forever)
    package static let receiptSharing = KindDescriptor(name: "burrow.receipt-sharing", category: .record(.latestPerKey, .ownFriendsAndGroups), maximumBytes: 64, retention: .forever)

    package static let all = [message, change, receipt, read, readBeyond, deleted, cleared, hidden, receiptSharing, HeldMark.kind, NotedMark.kind]
    package static let marks = [read, readBeyond, deleted, cleared, hidden, receiptSharing, HeldMark.kind, NotedMark.kind]
    static let readReceipts = Data("read-receipts".utf8)

    static func payload(_ kind: KindDescriptor, _ value: some Encodable) throws(BurrowError) -> AppPayload {
        guard case .message(let version, _) = kind.category, let bytes = try? Wire.encode(value) else { throw .invalid }
        guard bytes.count <= kind.maximumBytes else { throw .tooLarge(limit: kind.maximumBytes) }
        return AppPayload(kind: kind.name, version: version, bytes: bytes)
    }

    package static func decoded<Value: Decodable>(_ type: Value.Type, _ payload: AppPayload, _ kind: KindDescriptor) -> Value? {
        guard payload.kind == kind.name, case .message(let version, _) = kind.category, payload.version == version else { return nil }
        return try? Wire.decode(type, from: payload.bytes, limit: kind.maximumBytes)
    }
}
