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

package enum MediaFrame: Hashable, Sendable, Codable {
    case hello(version: UInt8, place: MediaPlace, muted: Bool)
    case muted(Bool)
    case people([MediaSeat])
    case refused

    package static let channel: ChannelName = "media"
    package static let version: UInt8 = 1
    package static let helloBytes = 256
    package static let maximumBytes = 64 << 10
}

extension VoiceFrame {
    static let kind: UInt8 = 1
    static let headerBytes = 8
    static let payloadLimit = 400

    func datagram(from slot: UInt16) -> Data {
        var bytes = Data(capacity: Self.headerBytes + self.bytes.count)
        bytes.append(Self.kind)
        withUnsafeBytes(of: slot.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: number.bigEndian) { bytes.append(contentsOf: $0) }
        bytes.append(loudness)
        return bytes + self.bytes
    }

    static func split(_ datagram: Data) -> (slot: UInt16, frame: VoiceFrame)? {
        guard datagram.first == kind, (headerBytes...headerBytes + payloadLimit).contains(datagram.count) else { return nil }
        let header = [UInt8](datagram.prefix(headerBytes))
        let slot = UInt16(header[1]) << 8 | UInt16(header[2])
        let number = header[3..<7].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return (slot, VoiceFrame(number: number, loudness: min(header[7], 127), bytes: Data(datagram.dropFirst(headerBytes))))
    }
}
