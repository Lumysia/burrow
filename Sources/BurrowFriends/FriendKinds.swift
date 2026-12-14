import BurrowCore
import BurrowPeople
import Foundation

package enum FriendStage: Hashable, Sendable {
    case received
    case sent
    case friend
    case ended
}

package enum Way: Hashable, Sendable, Codable {
    case invite(Ticket)
    case code(salt: Data)
    case restore(proof: Data)
}

package struct Ticket: Hashable, Sendable, Codable {
    package let id: Data
    package let secret: Data

    package static let idBytes = 16
    package static let secretBytes = 16

    package init(id: Data, secret: Data) {
        self.id = id
        self.secret = secret
    }

    package static func random() -> Ticket {
        Ticket(id: Randomness.bytes(idBytes), secret: Randomness.bytes(secretBytes))
    }
}

package struct InviteTerms: Hashable, Sendable, Codable {
    package let secret: Data
    package let uses: UInt32?
    package let expires: UInt64

    package init(secret: Data, uses: UInt32?, expires: UInt64) {
        self.secret = secret
        self.uses = uses
        self.expires = expires
    }
}

package struct InviteUse: Hashable, Sendable, Codable {
    package let invite: Data
    package let person: PersonID

    package init(invite: Data, person: PersonID) {
        self.invite = invite
        self.person = person
    }
}

package enum FriendKinds {
    package static let mine = KindDescriptor(name: "burrow.friend-mine", category: .record(.maximum, .own), maximumBytes: 64, retention: .forever)
    package static let theirs = KindDescriptor(name: "burrow.friend-theirs", category: .record(.maximum, .own), maximumBytes: 64, retention: .forever)
    package static let told = KindDescriptor(name: "burrow.friend-told", category: .record(.maximum, .own), maximumBytes: 64, retention: .forever)
    package static let ask = KindDescriptor(name: "burrow.friend-ask", category: .record(.latestPerKey, .own), maximumBytes: 256, retention: .forever)
    package static let route = KindDescriptor(name: "burrow.friend-route", category: .record(.addRemoveSet, .own), maximumBytes: 2048, retention: .forever)
    package static let profile = KindDescriptor(name: "burrow.friend-profile", category: .record(.latestPerKey, .own), maximumBytes: 20 * 1024, retention: .forever)
    package static let blocked = KindDescriptor(name: "burrow.blocked", category: .record(.addRemoveSet, .own), maximumBytes: 64, retention: .forever)
    package static let muted = KindDescriptor(name: "burrow.muted", category: .record(.addRemoveSet, .own), maximumBytes: 64, retention: .forever)
    package static let nickname = KindDescriptor(name: "burrow.nickname", category: .record(.latestPerKey, .own), maximumBytes: 1024, retention: .forever)
    package static let settings = KindDescriptor(name: "burrow.friend-settings", category: .record(.latestPerKey, .own), maximumBytes: 64, retention: .forever)
    package static let invite = KindDescriptor(name: "burrow.invite", category: .record(.latestPerKey, .own), maximumBytes: 256, retention: .forever)
    package static let inviteUse = KindDescriptor(name: "burrow.invite-use", category: .record(.growOnlySet, .own), maximumBytes: 256, retention: .forever)
    package static let inviteRevoked = KindDescriptor(name: "burrow.invite-revoked", category: .record(.growOnlySet, .own), maximumBytes: 64, retention: .forever)

    package static let finding = KindDescriptor(name: "burrow.finding", category: .record(.latestPerKey, .ownAndFriends), maximumBytes: 64, retention: .forever)

    package static let recovery = KindDescriptor(name: "burrow.recovery", category: .record(.latestPerKey, .ownAndFriends), maximumBytes: 64, retention: .forever)

    package static let all = [mine, theirs, told, ask, route, profile, blocked, muted, nickname, settings, invite, inviteUse, inviteRevoked, finding, recovery]
    package static let moved = [PeopleKinds.profile, finding, blocked, muted, nickname, settings, invite, inviteUse, inviteRevoked]
}

package enum FriendSetting: String, Sendable {
    case findableByCode = "findable-by-code"
    case codeSalt = "code-salt"
    case movedFrom = "moved-from"

    var key: Data { Data(rawValue.utf8) }
}
