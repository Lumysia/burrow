import BurrowCore
import BurrowSync
import Foundation

package struct DeviceLabel: Hashable, Sendable, Codable {
    package let name: String
    package let color: String?

    package init(name: String, color: String?) {
        self.name = name
        self.color = color
    }
}

package struct ReceivingKey: Hashable, Sendable, Codable {
    package let key: SealingKey
    package let issued: UInt64

    package init(key: SealingKey, issued: UInt64) {
        self.key = key
        self.issued = issued
    }
}

package struct DeviceEnd: Hashable, Sendable, Codable {
    package let person: PersonID
    package let device: DeviceID
    package let end: LogEnd?

    package init(person: PersonID, device: DeviceID, end: LogEnd?) {
        self.person = person
        self.device = device
        self.end = end
    }
}

package struct DeviceHeld: Hashable, Sendable, Codable {
    package let person: PersonID
    package let last: SignedEntry
}

package enum DeviceRequestNote: Hashable, Sendable, Codable {
    case asked(id: Data, key: VerifyingKey, name: String, via: DeviceID)
    case denied(id: Data)
    case left
}

package enum HandoverNote: Hashable, Sendable, Codable {
    case offered(list: Digest, recipient: Digest, sealed: Sealed)
    case received(list: Digest)
}

package enum PeopleKinds {
    package static let deviceLabel = KindDescriptor(name: "burrow.device-label", category: .record(.latestPerKey, .own), maximumBytes: 1024, retention: .forever)
    package static let receivingKey = KindDescriptor(name: "burrow.receiving-key", category: .record(.perDevice, .ownFriendsAndGroups), maximumBytes: 2048, retention: .forever)
    package static let deviceList = KindDescriptor(name: "burrow.device-list", category: .message(version: 1), maximumBytes: SignedDeviceList.maximumBytes, retention: .forever)
    package static let deviceEnd = KindDescriptor(name: "burrow.device-end", category: .message(version: 1), maximumBytes: 512, retention: .forever)
    package static let deviceHeld = KindDescriptor(name: "burrow.device-held", category: .message(version: 1), maximumBytes: SignedEntry.maximumBytes - 16 * 1024, retention: .forever)

    package static let deviceRequest = KindDescriptor(name: "burrow.device-request", category: .message(version: 1), maximumBytes: 4096, retention: .days(7))
    package static let keeperHandover = KindDescriptor(name: "burrow.keeper-handover", category: .message(version: 1), maximumBytes: 4096, retention: .days(30))

    package static let profile = KindDescriptor(name: "burrow.profile", category: .record(.latestPerKey, .ownFriendsAndGroups), maximumBytes: 16 * 1024, retention: .forever)

    package static let rootChange = KindDescriptor(name: "burrow.root-change", category: .message(version: 1), maximumBytes: SignedRootChange.maximumBytes, retention: .forever)

    package static let all = [rootChange, profile, deviceLabel, receivingKey, deviceList, deviceEnd, deviceHeld, deviceRequest, keeperHandover]
}

extension PeopleKinds {
    package static func ownProfile(in state: RecordState?) -> Profile {
        shownProfile(in: state) ?? Profile(name: "")
    }

    package static func profile(of person: PersonID, in scope: LogScope, from engine: SyncEngine) async -> Profile? {
        shownProfile(in: try? await engine.records(of: profile.name, rule: .latestPerKey, in: scope, of: person))
    }

    private static func shownProfile(in state: RecordState?) -> Profile? {
        guard case .latest(let values)? = state, let bytes = values[Data()] else { return nil }
        return try? Wire.decode(Profile.self, from: bytes, limit: profile.maximumBytes)
    }
}
