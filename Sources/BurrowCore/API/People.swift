import Foundation

public struct Profile: Hashable, Sendable, Codable {
    public var name: String
    public var avatar: FileRef?
    public var appFields: [String: Data]

    public init(name: String, avatar: FileRef? = nil, appFields: [String: Data] = [:]) {
        self.name = name
        self.avatar = avatar
        self.appFields = appFields
    }
}

public enum Relation: Hashable, Sendable, Codable {
    case none
    case requestSent
    case requestReceived
    case friend
    case blocked
}

public enum IdentityStatus: Hashable, Sendable {
    case trusted
    case changed(to: PersonID)
    case conflicting
}

public struct Activity: Hashable, Sendable, Codable {
    public var payload: Data
    public var room: RoomTicket?

    public init(payload: Data, room: RoomTicket? = nil) {
        self.payload = payload
        self.room = room
    }
}

public enum Presence: Hashable, Sendable {
    case online(Activity?)
    case offline(lastSeen: Date?)

    public var isOnline: Bool {
        if case .online = self { true } else { false }
    }
}

public struct Person: Identifiable, Hashable, Sendable {
    public let id: PersonID
    public var profile: Profile
    public var relation: Relation
    public var nickname: String?
    public var isMuted: Bool
    public var identity: IdentityStatus
    public var presence: Presence

    public init(
        id: PersonID,
        profile: Profile,
        relation: Relation,
        nickname: String? = nil,
        isMuted: Bool = false,
        identity: IdentityStatus = .trusted,
        presence: Presence = .offline(lastSeen: nil)
    ) {
        self.id = id
        self.profile = profile
        self.relation = relation
        self.nickname = nickname
        self.isMuted = isMuted
        self.identity = identity
        self.presence = presence
    }

    public var displayName: String { nickname ?? profile.name }
}

public struct Device: Identifiable, Hashable, Sendable {
    public let id: DeviceID
    public var name: String
    public var color: String?
    public var isThisDevice: Bool
    public var isKeeper: Bool
    public var presence: Presence

    public init(id: DeviceID, name: String, color: String? = nil, isThisDevice: Bool, isKeeper: Bool, presence: Presence = .offline(lastSeen: nil)) {
        self.id = id
        self.name = name
        self.color = color
        self.isThisDevice = isThisDevice
        self.isKeeper = isKeeper
        self.presence = presence
    }
}

public enum GroupRole: Int, Hashable, Comparable, Sendable, Codable, CaseIterable {
    case reader
    case member
    case inviter
    case admin

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct GroupMember: Hashable, Sendable, Codable {
    public let person: PersonID
    public var role: GroupRole

    public init(person: PersonID, role: GroupRole) {
        self.person = person
        self.role = role
    }
}

public struct ChatGroup: Identifiable, Hashable, Sendable {
    public let id: GroupID
    public var name: String
    public var avatar: FileRef?
    public var members: [GroupMember]
    public var myRole: GroupRole?
    public var isMuted: Bool
    public var manageable: Set<PersonID>
    public var isOutdated: Bool

    public init(id: GroupID, name: String, avatar: FileRef? = nil, members: [GroupMember], myRole: GroupRole?, isMuted: Bool = false, manageable: Set<PersonID> = [], isOutdated: Bool = false) {
        self.id = id
        self.name = name
        self.avatar = avatar
        self.members = members
        self.myRole = myRole
        self.isMuted = isMuted
        self.manageable = manageable
        self.isOutdated = isOutdated
    }

    var isListed: Bool { myRole != nil || isOutdated }
}

public struct Invite: Identifiable, Hashable, Sendable {
    public let id: Data
    public let link: URL
    public var usesLeft: Int?
    public var expires: Date

    public init(id: Data, link: URL, usesLeft: Int?, expires: Date) {
        self.id = id
        self.link = link
        self.usesLeft = usesLeft
        self.expires = expires
    }
}

public struct Introduction: Hashable, Sendable {
    public let person: PersonID
    public let profile: Profile

    public init(person: PersonID, profile: Profile) {
        self.person = person
        self.profile = profile
    }
}

public struct SafetyCode: Hashable, Sendable {
    public let words: [String]
    public let scannable: Data

    public init(words: [String], scannable: Data) {
        self.words = words
        self.scannable = scannable
    }
}
