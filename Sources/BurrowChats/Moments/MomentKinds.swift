import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation

package struct MomentPost: Hashable, Sendable, Codable {
    package let salt: Data
    package let text: String
    package let attachments: [Attachment]
    package let payload: AppPayload?
    package let postedAt: UInt64?
    package let hasAuthorNote: Bool?
}

package enum MomentAction: Hashable, Sendable, Codable {
    case comment(salt: Data, text: String, attachments: [Attachment]?, replyTo: CommentID?)
    case like(Bool)
    case delete
    case deleteComment(CommentID)
}

package struct MomentChange: Hashable, Sendable, Codable {
    package let moment: MomentID
    package let action: MomentAction
    package let madeAt: UInt64?
}

package struct MomentAuthorNote: Hashable, Sendable, Codable {
    package let moment: MomentID
    package let note: AppPayload
}

package struct MomentCopy: Hashable, Sendable, Codable {
    package let entry: SignedEntry
    package let list: SignedDeviceList
}

package enum MomentKinds {
    package static let post = KindDescriptor(name: "burrow.moment", category: .message(version: 1), maximumBytes: 120 * 1024, retention: .days(retentionDays))
    package static let change = KindDescriptor(name: "burrow.moment-change", category: .message(version: 1), maximumBytes: 48 * 1024, retention: .days(retentionDays))
    package static let copy = KindDescriptor(name: "burrow.moment-copy", category: .message(version: 1), maximumBytes: 96 * 1024, retention: .days(retentionDays))
    package static let authorNote = KindDescriptor(name: "burrow.moment-author-note", category: .message(version: 1), maximumBytes: 8 * 1024, retention: .days(retentionDays))
    package static let all = [post, change, copy, authorNote]
    static let retentionDays = 30
    static let saltBytes = 16

    static func id(author: PersonID, salt: Data) -> MomentID? {
        try? MomentID(bytes: Suite.one.digest(.momentID, author.bytes, salt).bytes)
    }

    static func commentID(moment: MomentID, author: PersonID, salt: Data) -> CommentID? {
        try? CommentID(bytes: Suite.one.digest(.momentComment, moment.bytes, author.bytes, salt).bytes)
    }

    static func salt() -> Data {
        Data((0..<saltBytes).map { _ in UInt8.random(in: .min ... .max) })
    }
}
