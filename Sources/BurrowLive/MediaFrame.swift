import BurrowCore
import BurrowSync
import Foundation

package enum MediaPlace: Hashable, Sendable, Codable {
    case room(RoomID)
    case conversation(LogScope, joined: UInt64)
}

package struct MediaSeat: Hashable, Sendable, Codable {
    package let slot: UInt16
    package let muted: Bool
    package let silenced: Bool
}

package enum ShareNote: Hashable, Sendable, Codable {
    case offered(details: Data, held: Bool)
    case ended
    case watch(Bool)
    case refresh
    case pad(Bool)
}

package enum MediaFrame: Hashable, Sendable, Codable {
    case hello(version: UInt8, place: MediaPlace, muted: Bool)
    case muted(Bool)
    case people([MediaSeat])
    case refused
    case share(slot: UInt16, note: ShareNote)

    package static let channel: ChannelName = "media"
    package static let version: UInt8 = 1
    package static let helloBytes = 256
    package static let noteBytes = 1024
    package static let maximumBytes = 64 << 10
}
