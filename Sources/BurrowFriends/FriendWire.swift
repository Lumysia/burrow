import BurrowCore
import BurrowNetwork
import Foundation

package enum TalkStage: String, Hashable, Sendable, Codable {
    case asked
    case heard
    case friends
    case ended
}

package struct FriendRequest: Hashable, Sendable, Codable {
    package let profile: Profile
    package let reply: Data
    package let way: Way?

    package init(profile: Profile, reply: Data, way: Way?) {
        self.profile = profile
        self.reply = reply
        self.way = way
    }
}

package enum FriendFrame: Hashable, Sendable, Codable {
    case hello(way: Way?)
    case introduce(profile: Profile)
    case unknown
    case stage(TalkStage, request: FriendRequest?, answer: Bool)
    case pointers([BoardPointer])

    package static let channel: ChannelName = "friends"
    package static let maximumBytes = 32 * 1024
}

package struct InviteLink: Hashable, Sendable, Codable {
    package let person: PersonID
    package let ticket: Ticket
    package let device: DeviceID
    package let address: DeviceAddress?

    package static let prefix = "burrow:invite/"
    package static let maximumBytes = 2048

    package init(person: PersonID, ticket: Ticket, device: DeviceID, address: DeviceAddress?) {
        self.person = person
        self.ticket = ticket
        self.device = device
        self.address = address
    }

    package init?(_ url: URL) {
        let text = url.absoluteString
        guard let start = text.range(of: Self.prefix)?.upperBound ?? text.range(of: "#")?.upperBound,
              let bytes = Base32.decode(String(text[start...])),
              let link = try? Wire.decode(InviteLink.self, from: bytes, limit: Self.maximumBytes)
        else { return nil }
        self = link
    }

    package var url: URL {
        URL(string: Self.prefix + Base32.encode((try? Wire.encode(self)) ?? Data()))!
    }
}
