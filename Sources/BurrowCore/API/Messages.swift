import Foundation

public enum Limits {
    public static let textBytes = 16 * 1024
    public static let attachments = 16
    public static let commentAttachments = 4
    public static let activityBytes = 1024
    public static let momentPayloadBytes = 4 * 1024
    public static let kindBytes = 120 * 1024
    public static let roomDetailsBytes = 1024
    public static let callPeople = 8
    public static let shareDetailsBytes = 512
    public static let soundBytes = 1000
    public static let padStateBytes = 64
    public static let devices = 12
    public static let groupMembers = 64
}

public struct KindName: Hashable, Comparable, Sendable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    public var description: String { rawValue }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct AppPayload: Hashable, Sendable, Codable {
    public let kind: KindName
    public let version: UInt32
    public let bytes: Data

    public init(kind: KindName, version: UInt32, bytes: Data) {
        self.kind = kind
        self.version = version
        self.bytes = bytes
    }
}

public enum MessageContent: Hashable, Sendable, Codable {
    case text(String)
    case app(AppPayload)
    case retracted
}

public struct FileRef: Hashable, Sendable, Codable {
    public let id: FileID
    public let size: UInt64

    public init(id: FileID, size: UInt64) {
        self.id = id
        self.size = size
    }
}

public struct AttachmentOriginal: Hashable, Sendable, Codable {
    public let file: FileRef
    public var name: String
    public var mediaType: String

    public init(file: FileRef, name: String, mediaType: String) {
        self.file = file
        self.name = name
        self.mediaType = mediaType
    }
}

public struct Attachment: Hashable, Sendable, Codable {
    public let file: FileRef
    public var name: String
    public var mediaType: String
    public var thumbnail: Data?
    public var original: AttachmentOriginal?

    public init(file: FileRef, name: String, mediaType: String, thumbnail: Data? = nil, original: AttachmentOriginal? = nil) {
        self.file = file
        self.name = name
        self.mediaType = mediaType
        self.thumbnail = thumbnail
        self.original = original
    }
}

public enum HeldBy: Int, Hashable, Sendable, Codable {
    case ownDevice
    case mutualFriend
    case mail
}

public enum Delivery: Hashable, Comparable, Sendable, Codable {
    case local
    case held(HeldBy)
    case received

    private var rank: Int {
        switch self {
        case .local: 0
        case .held: 1
        case .received: 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

public enum Arrival: Hashable, Sendable {
    case live
    case backfill
}

public enum MessageStatus: Hashable, Sendable {
    case sending
    case held(HeldBy)
    case delivered
    case read
}

public struct MessageReceipts: Hashable, Sendable {
    public var read: Set<PersonID>
    public var readAt: [PersonID: Date]
    public var delivered: Set<PersonID>
    public var awaited: Set<PersonID>
    public var unshared: Set<PersonID>

    public init(read: Set<PersonID> = [], readAt: [PersonID: Date] = [:], delivered: Set<PersonID> = [], awaited: Set<PersonID> = [], unshared: Set<PersonID> = []) {
        self.read = read
        self.readAt = readAt
        self.delivered = delivered
        self.awaited = awaited
        self.unshared = unshared
    }

    public var isReadByAll: Bool { !read.isEmpty && awaited.isEmpty }
}

public struct Message: Identifiable, Hashable, Sendable {
    public let id: MessageID
    public let sender: PersonID
    public let sentAt: Date
    public var content: MessageContent
    public var attachments: [Attachment]
    public var replyTo: MessageID?
    public var isEdited: Bool
    public var delivery: Delivery?
    public var receipts: MessageReceipts
    public var isRead: Bool
    public var arrival: Arrival

    public init(
        id: MessageID,
        sender: PersonID,
        sentAt: Date,
        content: MessageContent,
        attachments: [Attachment] = [],
        replyTo: MessageID? = nil,
        isEdited: Bool = false,
        delivery: Delivery? = nil,
        receipts: MessageReceipts = MessageReceipts(),
        isRead: Bool,
        arrival: Arrival = .live
    ) {
        self.id = id
        self.sender = sender
        self.sentAt = sentAt
        self.content = content
        self.attachments = attachments
        self.replyTo = replyTo
        self.isEdited = isEdited
        self.delivery = delivery
        self.receipts = receipts
        self.isRead = isRead
        self.arrival = arrival
    }

    public var status: MessageStatus? {
        guard let delivery else { return nil }
        if !receipts.read.isEmpty { return .read }
        switch delivery {
        case .local: return .sending
        case .held(let holder): return .held(holder)
        case .received: return .delivered
        }
    }
}

public struct FileLocation: Hashable, Sendable, Codable {
    public let root: String
    public let path: String

    public init(root: String, path: String) {
        self.root = root
        self.path = path
    }
}

public enum FileSource: Hashable, Sendable {
    case copy(URL)
    case inPlace(FileLocation)
}

public enum FileReaders: Hashable, Sendable, Codable {
    case ownDevices
    case messageReaders
}

public struct AttachmentDraft: Hashable, Sendable {
    public struct Original: Hashable, Sendable {
        public var source: FileSource
        public var name: String
        public var mediaType: String

        public init(source: FileSource, name: String, mediaType: String) {
            self.source = source
            self.name = name
            self.mediaType = mediaType
        }
    }

    public var source: FileSource
    public var name: String
    public var mediaType: String
    public var thumbnail: Data?
    public var original: Original?

    public init(source: FileSource, name: String, mediaType: String, thumbnail: Data? = nil, original: Original? = nil) {
        self.source = source
        self.name = name
        self.mediaType = mediaType
        self.thumbnail = thumbnail
        self.original = original
    }

    package func attachment(file: FileRef, original picked: FileRef?) -> Attachment {
        let kept = original.flatMap { original in picked.flatMap { $0 == file ? nil : AttachmentOriginal(file: $0, name: original.name, mediaType: original.mediaType) } }
        return Attachment(file: file, name: name, mediaType: mediaType, thumbnail: thumbnail, original: kept)
    }
}

public struct Draft: Hashable, Sendable {
    public var content: MessageContent
    public var attachments: [AttachmentDraft]
    public var replyTo: MessageID?

    public init(_ content: MessageContent, attachments: [AttachmentDraft] = [], replyTo: MessageID? = nil) {
        self.content = content
        self.attachments = attachments
        self.replyTo = replyTo
    }
}

public enum MomentAudience: Hashable, Sendable {
    case friends(Set<PersonID>)
    case group(GroupID)
}

public struct MomentComment: Identifiable, Hashable, Sendable {
    public let id: CommentID
    public let author: PersonID
    public let postedAt: Date
    public var text: String
    public var attachments: [Attachment]
    public var replyTo: CommentID?

    public init(id: CommentID, author: PersonID, postedAt: Date, text: String, attachments: [Attachment] = [], replyTo: CommentID? = nil) {
        self.id = id
        self.author = author
        self.postedAt = postedAt
        self.text = text
        self.attachments = attachments
        self.replyTo = replyTo
    }
}

package extension Moment {
    func concerns(_ person: PersonID, _ comment: MomentComment) -> Bool {
        author == person || comments.contains { $0.id == comment.replyTo && $0.author == person }
    }

    func chat(with person: PersonID) -> Scope {
        if case .group(let group) = audience { .group(group) } else { .pair(person) }
    }
}

public struct Moment: Identifiable, Hashable, Sendable {
    public let id: MomentID
    public let author: PersonID
    public let postedAt: Date
    public var text: String
    public var attachments: [Attachment]
    public var payload: AppPayload?
    public var authorNote: AppPayload?
    public var awaitsAuthorNote: Bool
    public var audience: MomentAudience?
    public var comments: [MomentComment]
    public var likes: Set<PersonID>

    public init(
        id: MomentID,
        author: PersonID,
        postedAt: Date,
        text: String,
        attachments: [Attachment] = [],
        payload: AppPayload? = nil,
        authorNote: AppPayload? = nil,
        awaitsAuthorNote: Bool = false,
        audience: MomentAudience? = nil,
        comments: [MomentComment] = [],
        likes: Set<PersonID> = []
    ) {
        self.id = id
        self.author = author
        self.postedAt = postedAt
        self.text = text
        self.attachments = attachments
        self.payload = payload
        self.authorNote = authorNote
        self.awaitsAuthorNote = awaitsAuthorNote
        self.audience = audience
        self.comments = comments
        self.likes = likes
    }
}
