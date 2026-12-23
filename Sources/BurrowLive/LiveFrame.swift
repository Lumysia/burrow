import BurrowCore
import Foundation

package enum LivePurpose: Hashable, Sendable, Codable {
    case app(String)
    case room(ticket: Data)

    var isApp: Bool {
        if case .app = self { true } else { false }
    }
}

package enum LiveFrame: Hashable, Sendable, Codable {
    case open(id: Data, purpose: LivePurpose)
    case opened
    case resume(id: Data, received: UInt64)
    case resumed(received: UInt64)
    case refused
    case full
    case message(UInt64, Data)
    case datagram(Data)
    case received(UInt64)
    case end

    package static let channel: ChannelName = "live"
    package static let idBytes = 16
    package static let overhead = 64
    package static let maximumBytes = (16 << 20) - 4
    package static let messageLimit = maximumBytes - overhead
    package static let datagramLimit = 64 * 1024
    package static let openingBytes = 1024
    package static let nameBytes = 128
}
