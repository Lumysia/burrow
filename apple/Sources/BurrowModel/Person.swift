import Foundation
import BurrowKit

public enum Avatar: Equatable, Hashable, Sendable {
    case preset(String)
    case picture(String)

    init?(_ profile: Profile, presetField: String) {
        if let hash = profile.picture {
            self = .picture(hash.hex)
        } else if let preset = profile.fields[presetField], !preset.isEmpty {
            self = .preset(preset)
        } else {
            return nil
        }
    }
}

public struct Person: Identifiable, Equatable, Sendable {
    public enum Status: Int, Comparable, Sendable {
        case offline = 0, online = 1, active = 2

        public static func < (a: Status, b: Status) -> Bool { a.rawValue < b.rawValue }
    }

    public var id: String
    public var username: String
    public var name: String
    public var friendCode: String
    public var color: String?
    public var presence: Presence
    public var favorite: Bool
    public var since: Date?
    public var avatar: Avatar?
    public var muted = false
    public var nickname = ""
    public var lastSeen: Date?
    public var compat: Compat?

    public init(id: String, username: String, name: String = "", friendCode: String = "", color: String? = nil,
                presence: Presence = .offline, favorite: Bool = false, since: Date? = nil, avatar: Avatar? = nil) {
        self.id = id
        self.username = username
        self.name = name
        self.friendCode = friendCode
        self.color = color
        self.presence = presence
        self.favorite = favorite
        self.since = since
        self.avatar = avatar
    }

    public var displayName: String { nickname.isEmpty ? ownName : nickname }
    public var ownName: String { name.isEmpty ? username : name }

    public var status: Status {
        switch presence {
        case .offline: .offline
        case .online: .online
        case .active: .active
        }
    }
}

public struct FriendList: Equatable, Sendable {
    public var friends: [Person]
    public var requests: [Person]
    public var sent: [Person]

    public init(friends: [Person] = [], requests: [Person] = [], sent: [Person] = []) {
        self.friends = friends
        self.requests = requests
        self.sent = sent
    }

    public var sortedFriends: [Person] {
        friends.sorted {
            if $0.favorite != $1.favorite { return $0.favorite }
            if $0.status != $1.status { return $0.status > $1.status }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }
}

public enum FriendAction: String, CaseIterable, Sendable {
    case accept, decline, remove, block, unblock
}

public struct FoundPerson: Equatable, Sendable {
    public var person: String
    public var name: String
    public var preset: String?
    public var color: String
    var invite: String

    public init(person: String, name: String, preset: String?, color: String, invite: String) {
        self.person = person
        self.name = name
        self.preset = preset
        self.color = color
        self.invite = invite
    }
}

public struct Notice: Hashable, Sendable {
    public let kind: String
    public let reason: String?

    public init(_ kind: String, reason: String? = nil) {
        self.kind = kind
        self.reason = reason
    }

    public static let unreachable = Notice("unreachable")
    public static let notAnInvite = Notice("notAnInvite")
    public static let ownInvite = Notice("ownInvite")
    public static let codeNotFound = Notice("codeNotFound")
    public static let notACode = Notice("notACode")
    public static let alreadyFriends = Notice("alreadyFriends")

    public static let theyNeedUpdate = Notice("theyNeedUpdate")
    public static let weNeedUpdate = Notice("weNeedUpdate")

    public static func failed(_ reason: String) -> Notice { Notice("failed", reason: reason) }

    public static func of(_ error: Error) -> Notice {
        switch error as? BurrowError {
        case .TheyNeedUpdate?: .theyNeedUpdate
        case .WeNeedUpdate?: .weNeedUpdate
        default: .failed(Friends.reason(error))
        }
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

extension Notice: CustomStringConvertible {
    public var description: String { reason.map { "\(kind): \($0)" } ?? kind }
}
