import BurrowCore
import Foundation

package struct StatusItem: Hashable, Sendable, Codable {
    package let kind: String
    package let key: String
    package let value: Data?
    package let ttl: UInt64

    package static let channel: ChannelName = "status"
    package static let maximumBytes = 96 * 1024
    package static let valueLimit = 64 * 1024
    package static let longestTTL: UInt64 = 86_400_000

    package init(kind: KindName, key: String, value: Data?, ttl: Duration) {
        self.kind = kind.rawValue
        self.key = key
        self.value = value
        self.ttl = ttl.milliseconds
    }

    var slot: StatusSlot { StatusSlot(kind: KindName(kind), key: key) }

    var lifetime: Duration { .milliseconds(Int64(min(ttl, Self.longestTTL))) }
}

package struct StatusSlot: Hashable, Sendable {
    package let kind: KindName
    package let key: String

    package init(kind: KindName, key: String) {
        self.kind = kind
        self.key = key
    }
}

package struct StatusChange: Sendable {
    package let kinds: Set<KindName>
    package let devices: Set<PeerDevice>
}

extension Duration {
    var milliseconds: UInt64 {
        let (seconds, attoseconds) = components
        return UInt64(clamping: max(seconds, 0).multipliedReportingOverflow(by: 1000).partialValue + attoseconds / 1_000_000_000_000_000)
    }
}
