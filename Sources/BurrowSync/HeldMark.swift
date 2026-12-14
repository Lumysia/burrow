import BurrowCore
import Foundation

package struct HeldMark: Hashable, Sendable, Codable {
    package let scope: LogScope
    package let author: DeviceID
    package let heldBy: HeldBy

    package init(scope: LogScope, author: DeviceID, heldBy: HeldBy) {
        self.scope = scope
        self.author = author
        self.heldBy = heldBy
    }

    package static let kind = KindDescriptor(name: "burrow.held", category: .record(.maximum, .own), maximumBytes: 1024, retention: .forever)
}

package enum NotedMark {
    package static let kind = KindDescriptor(name: "burrow.noted", category: .record(.maximum, .own), maximumBytes: 1024, retention: .forever)
}
