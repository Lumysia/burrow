import BurrowCore
import Foundation

package enum LiveKinds {
    package static let presence = KindDescriptor(name: "burrow.presence", category: .status(.ownAndFriends, expiry: .seconds(90)), maximumBytes: Limits.activityBytes + RoomTicket.maximumBytes + 64, retention: .forever)
    package static let settings = KindDescriptor(name: "burrow.presence-settings", category: .record(.latestPerKey, .own), maximumBytes: 64, retention: .forever)
    package static let lastSeen = KindDescriptor(name: "burrow.last-seen", category: .record(.perDevice, .own), maximumBytes: 96 * 1024, retention: .forever)
    package static let callsAnswered = KindDescriptor(name: "burrow.calls-answered", category: .record(.maximum, .own), maximumBytes: 256, retention: .forever)

    package static let all = [presence, settings, lastSeen, callsAnswered]
}

package enum PresenceSetting: String, Sendable {
    case hidden

    var key: Data { Data(rawValue.utf8) }
}

package struct PresenceStatus: Hashable, Sendable, Codable {
    package let payload: Data?
    package let room: Data?

    package init(payload: Data?, room: Data?) {
        self.payload = payload
        self.room = room
    }

    var activity: Activity? {
        guard payload != nil || room != nil else { return nil }
        return Activity(payload: payload ?? Data(), room: room.map(RoomTicket.init(bytes:)))
    }
}

package struct SeenDevice: Hashable, Sendable, Codable {
    package let device: PeerDevice
    package let at: UInt64
}

extension RoomTicket {
    package static let maximumBytes = 512
}
